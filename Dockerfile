FROM ruby:4.1.0-slim

ENV APP_ROOT=/usr/src/app
ENV DATABASE_PORT=5432
WORKDIR $APP_ROOT

# * Setup system
# * Install Ruby dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    libclang-dev \
    git \
    nodejs \
    libpq-dev \
    tzdata \
    curl \
    libyaml-dev \
    libcurl4-openssl-dev \
    libjemalloc2 \
 && rm -rf /var/lib/apt/lists/* \
 && ln -sf $(find /usr/lib -name 'libjemalloc.so.2' -print -quit) /usr/local/lib/libjemalloc.so.2

ENV LD_PRELOAD=/usr/local/lib/libjemalloc.so.2
ENV RUBY_YJIT_ENABLE=1

# Will invalidate cache as soon as the Gemfile changes
COPY Gemfile Gemfile.lock .ruby-version $APP_ROOT/

RUN bundle config --global frozen 1 \
 && bundle config set without 'test' \
 && bundle install --jobs 2

# ========================================================
# Application layer

# Copy application code
COPY . $APP_ROOT


# Precompile assets for a production environment.
# This is done to include assets in production images on Dockerhub.
RUN SECRET_KEY_BASE=1 RAILS_ENV=production bundle exec rake assets:precompile

RUN useradd --create-home app \
 && mkdir -p tmp/pids log \
 && chown -R app tmp log db/schema.rb
USER app

# Startup
CMD ["bin/docker-start"]