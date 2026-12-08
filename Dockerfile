# Use Ruby 3.4.13 slim image (better Windows compatibility)
FROM ruby:3.4.13-slim

# Install system dependencies without version pinning for compatibility
# Note: Using latest available versions from Debian repositories
# hadolint ignore=DL3008
RUN apt-get update -qq && apt-get install -y --no-install-recommends \
    build-essential \
    libpq-dev \
    libyaml-dev \
    libargon2-dev \
    git \
    tzdata \
    curl \
    libexpat1 \
    libcap2 \
    && rm -rf /var/lib/apt/lists/*

# Set working directory
WORKDIR /app

# Copy Gemfile (and Gemfile.lock if it exists)
COPY Gemfile ./
COPY Gemfile.lock* ./

# Install Ruby dependencies
RUN bundle install --jobs 4 --retry 3

# Copy application code
COPY . .

# Create user to run the application
RUN groupadd -g 1000 app && \
    useradd -u 1000 -g app -m -s /bin/bash app

# Change ownership of the app directory and bundle directory
RUN chown -R app:app /app /usr/local/bundle

# Switch to the app user
USER app

# Expose port 3000 (Rails default)
EXPOSE 3000

# Health check
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD curl -f http://localhost:3000/health || exit 1

# Start the Rails server
CMD ["bundle", "exec", "rails", "server", "-b", "0.0.0.0"]