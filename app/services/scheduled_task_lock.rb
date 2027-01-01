class ScheduledTaskLock
  TTL = 15.minutes.to_i
  RENEW = "if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('EXPIRE', KEYS[1], ARGV[2]) end"
  RELEASE = "if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) end"

  attr_reader :key

  def initialize(task)
    @task = task
    @key = "dependabot:#{Rails.env}:#{task}"
    @token = SecureRandom.hex(16)
  end

  def synchronize
    acquired = REDIS.set(key, @token, nx: true, ex: TTL)
    return puts "Skipping #{@task} because it is already running" unless acquired

    # A task can take longer than the lease.
    stop = Queue.new
    heartbeat = Thread.new do
      until stop.pop(timeout: 60)
        begin
          break unless renew
        rescue Redis::BaseError => error
          Rails.logger.warn("Could not renew #{@task} lock: #{error.class}")
        end
      end
    end
    yield self
  ensure
    if acquired
      stop << true
      heartbeat&.join
      REDIS.eval(RELEASE, keys: [key], argv: [@token])
    end
  end

  def renew
    REDIS.eval(RENEW, keys: [key], argv: [@token, TTL]) == 1
  end

  def verify!
    raise "Lost #{@task} lock" unless renew
  end
end
