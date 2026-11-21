require "redis"
require "oj"
require "polygonio"
require "pg"
require "sentry-ruby"
require "tzinfo"
require "uri"
require "json"
require "time"
require "securerandom"

Sentry.init { |config| config.dsn = ENV["SENTRY_DSN"] }

REDIS_URL    = ENV.fetch("REDIS_URL")
DATABASE_URL = ENV.fetch("DATABASE_URL")
API_KEY      = ENV.fetch("API_KEY")

SIX_DAYS        = 518400
SAMPLE_INTERVAL = 60
STALE_AFTER     = 55
BACKOFF         = 60
JOIN_TIMEOUT    = 10
FEED_DELAY      = 900
REDIS_PAUSE     = 1

TZ = TZInfo::Timezone.get("America/New_York")

DB = URI.parse(DATABASE_URL)

PG_OPTS = {
  host:     DB.host,
  port:     DB.port,
  dbname:   DB.path.delete_prefix("/"),
  user:     DB.user,
  password: DB.password,

  connect_timeout: 2,
  options:         "-c statement_timeout=10000 -c application_name=ingester"
}.freeze

REDIS_OPTS = {
  url: REDIS_URL,
  ssl: true,
  connect_timeout: 0.5,
  reconnect_attempts: 0,
}.freeze

HOLIDAYS = Set.new(%w[
  2026-01-01 2026-01-19 2026-02-16 2026-04-03 2026-05-25
  2026-06-19 2026-07-03 2026-09-07 2026-11-26 2026-12-25
  2027-01-01 2027-01-18 2027-02-15 2027-03-26 2027-05-31
  2027-06-18 2027-07-05 2027-09-06 2027-11-25 2027-12-24
  2028-01-17 2028-02-21 2028-04-14 2028-05-29 2028-06-19
  2028-07-04 2028-09-04 2028-11-23 2028-12-25
]).freeze

EARLY_CLOSES = Set.new(%w[
  2026-11-27 2026-12-24
  2027-11-26
  2028-07-03 2028-11-24
]).freeze

IngesterState = Struct.new(
  :boot_id,
  :connection_id,
  :first_message_at,
  :last_message_at,
  :last_error,
  :frames,
  :events,
  :sum_lag_ms,
  :sampled_events,
  :symbols,
  :sum_process_ms,
  :sum_idle_ms,
  :last_frame_end_at,

  :backoff,
  :got_sigterm,
  :force_disconnect,
  :subscriber,
  :spawned_at,
  keyword_init: true
)

STATE = IngesterState.new(
  boot_id:          SecureRandom.uuid,
  got_sigterm:      false,
  backoff:          false,
  force_disconnect: false,
  frames:           0,
  events:           0,
  sum_lag_ms:       0,
  sampled_events:   0,
  sum_process_ms:   0,
  sum_idle_ms:      0,
  symbols:          Set.new
)

WRITE_SAMPLE_LOCK = Mutex.new

def fetch_tickers
  db = nil
  db = PG.connect(PG_OPTS)
  db.exec('SELECT symbol FROM tickers WHERE delisted_at IS NULL').map { |row| row['symbol'] }
ensure
  db&.close
end

def session_open?
  now = TZ.to_local(Time.now - FEED_DELAY)
  return false if now.saturday? || now.sunday?

  date = now.strftime('%Y-%m-%d')
  return false if HOLIDAYS.include?(date)

  close_hour = EARLY_CLOSES.include?(date) ? 17 : 20
  minutes = (now.hour * 60) + now.min
  minutes >= 240 && minutes < close_hour * 60
end

def derive_state
  return 'shutdown'   if STATE.got_sigterm
  return 'backoff'    if STATE.backoff
  return 'booting'    if STATE.subscriber.nil?
  return 'dead'       unless STATE.subscriber.alive?

  silence = Time.now - (STATE.last_message_at || STATE.spawned_at)
  return 'connecting' if STATE.last_message_at.nil? && silence < STALE_AFTER
  return 'idle'       unless session_open?
  return 'stale'      if silence > STALE_AFTER

  return 'streaming'
end

def write_sample!(kind = 'tick', cause: nil, detail: nil)
  row = seen = nil

  WRITE_SAMPLE_LOCK.synchronize do
    seen = STATE.symbols
    row = {
      at:               Time.now.iso8601(6),
      boot_id:          STATE.boot_id,
      connection_id:    STATE.connection_id,
      kind:             kind,
      state:            derive_state,
      cause:            cause,
      frames:           STATE.frames,
      events:           STATE.events,
      symbols:          seen.size,
      sum_lag_ms:       STATE.sum_lag_ms,
      sampled_events:   STATE.sampled_events,
      sum_process_ms:   STATE.sum_process_ms.round,
      sum_idle_ms:      STATE.sum_idle_ms.round,
      last_message_at:  STATE.last_message_at&.iso8601(6),
      first_message_at: STATE.first_message_at&.iso8601(6),
      detail:           detail && JSON.generate(detail)
    }

    STATE.symbols        = Set.new
    STATE.sum_lag_ms     = 0
    STATE.sampled_events = 0
  end

  columns       = row.keys.join(', ')
  param_markers = (1..row.size).map { |i| "$#{i}" }.join(', ')
  sql = "INSERT INTO ingester_samples (#{columns}) VALUES (#{param_markers})"

  db = nil
  begin
    db = PG.connect(PG_OPTS)
    db.exec_params(sql, row.values)
  rescue => e
    WRITE_SAMPLE_LOCK.synchronize do
      STATE.sum_lag_ms     += row[:sum_lag_ms]
      STATE.sampled_events += row[:sampled_events]
      STATE.symbols.merge(seen)
    end
    Sentry.capture_exception(e, extra: row.slice(:at, :kind, :state, :cause, :boot_id, :connection_id))
  ensure
    db&.close
  end
end

shutdown = Queue.new
Signal.trap('TERM') { shutdown.push(:term) }

Thread.new do
  shutdown.pop
  STATE.got_sigterm = true
  write_sample!('transition', cause: 'sigterm')
  Sentry.close
  exit!(0)
end

Thread.new do
  loop do
    sleep(SAMPLE_INTERVAL - (Time.now.to_f % SAMPLE_INTERVAL))
    write_sample!
  rescue => e
    Sentry.capture_exception(e)
  end
end

write_sample!('transition', cause: 'boot')

tickers = nil

loop do
  begin
    fetched = fetch_tickers
    raise "no listed tickers" if fetched.empty?
    write_sample!('transition', cause: 'tickers_fetched',
                  detail: { count: fetched.size,
                            added: tickers && (fetched - tickers).size,
                            removed: tickers && (tickers - fetched).size }.compact)
    tickers = fetched
  rescue => e
    write_sample!('transition', cause: 'tickers_failed',
                  detail: { error: { class: e.class.name, message: e.message }, kept: tickers&.size }.compact)
    Sentry.capture_exception(e)
    raise if tickers.nil?
  end

  symbols = "A.#{tickers.join(',A.')}"

  STATE.connection_id    = SecureRandom.uuid
  STATE.last_message_at  = nil
  STATE.first_message_at = nil

  STATE.spawned_at         = Time.now
  STATE.backoff            = false
  STATE.last_error         = nil
  STATE.force_disconnect   = false
  STATE.last_frame_end_at  = nil

  subscriber = Thread.new do
    redis        = Redis.new(REDIS_OPTS)
    last_epoch   = {}
    paused_until = nil

    begin
      client = Polygonio::Websocket::Client.new('stocks', API_KEY, delayed: true)

      client.subscribe(symbols) do |message|
        now = Time.now

        if STATE.last_frame_end_at
          STATE.sum_idle_ms += (now - STATE.last_frame_end_at) * 1000
        end

        STATE.first_message_at = now if STATE.last_message_at.nil?
        STATE.last_message_at  = now

        STATE.frames += 1
        STATE.events += message.size

        next if paused_until && now < paused_until

        redis.pipelined do |pipe|
          message.each do |data|
            next if last_epoch[data.sym] && data.e < last_epoch[data.sym]
            last_epoch[data.sym] = data.e

            lag_ms = ((now.to_f * 1000) - data.e).to_i
            STATE.sum_lag_ms += lag_ms
            STATE.sampled_events += 1
            STATE.symbols << data.sym

            if data.c.to_f > 0
              pipe.setex("price:#{data.sym}", SIX_DAYS, data.c)
              pipe.publish("price_channel:#{data.sym}", data.c.to_json)
            end

            if data.op.to_f > 0
              pipe.setex("open:#{data.sym}", SIX_DAYS, data.op)
            end
          end
        end
        paused_until = nil

        finished = Time.now
        STATE.sum_process_ms    += (finished - now) * 1000
        STATE.last_frame_end_at  = finished
      rescue Redis::BaseConnectionError => e
        Sentry.capture_exception(e) unless paused_until
        paused_until = Time.now + REDIS_PAUSE
      end
    rescue => e
      if e.is_a?(Dry::Struct::Error) && e.message.include?('force_disconnect')
        STATE.force_disconnect = true
      else
        STATE.last_error = { class: e.class.name, message: e.message }
        Sentry.capture_exception(e)
      end
    ensure
      begin
        redis.close
      rescue StandardError
        nil
      end
    end
  end

  STATE.subscriber = subscriber
  write_sample!('transition', cause: 'subscriber_spawned')

  loop do
    sleep(SAMPLE_INTERVAL)
    break unless subscriber.alive?
    break if derive_state == 'stale' #we can detect this faster if bored, by reducing how long we sleep, and reconnect faster by reducing backoff
  end

  reason = if subscriber.alive?
             'stale'
           elsif STATE.force_disconnect
             'force_disconnect'
           elsif STATE.last_error
             'error'
           else
             'closed'
           end

  subscriber.kill

  joined = begin
    subscriber.join(JOIN_TIMEOUT)
  rescue Exception => e
    STATE.last_error ||= { class: e.class.name, message: e.message }
    Sentry.capture_exception(e)
    nil
  end

  STATE.backoff = true
  write_sample!('transition', cause: reason, detail: { join_timed_out: joined.nil?, error: STATE.last_error }.compact)

  STATE.connection_id  = nil
  STATE.subscriber     = nil
  STATE.frames         = 0
  STATE.events         = 0
  STATE.sum_process_ms = 0
  STATE.sum_idle_ms    = 0

  sleep(BACKOFF)
end