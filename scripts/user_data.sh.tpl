#!/bin/bash
set -euo pipefail

# ================================================================
# Configuration injected by Terraform via templatefile
# ================================================================
export DB_HOST="${db_host}"
export DB_PORT="${db_port}"
export DB_DATABASE="${db_database}"
export DB_USERNAME="${db_username}"
export DB_PASSWORD="${db_password}"
export APP_URL="${app_url}"
export APP_ENV="${app_env}"
export APP_SOURCE_URL="${app_source_url}"
export APP_SOURCE_TYPE="${app_source_type}"

APP_DIR="/var/www/velstore"
LOG_FILE="/var/log/velstore-deploy.log"

log() {
  echo "[$(date '+%F %T')] ${"$"}*" | tee -a "${"$"}LOG_FILE"
}

log "===== Starting velstore deployment on $(hostname) ====="

# ---------------------------------------------------------------
# 1. Install system packages (PHP 8.1 from Ubuntu 22.04 repos)
# ---------------------------------------------------------------
log "Installing system packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y

apt-get install -y \
    nginx \
    php8.1-fpm php8.1-cli php8.1-common php8.1-mysql php8.1-zip \
    php8.1-gd php8.1-mbstring php8.1-curl php8.1-xml php8.1-bcmath \
    php8.1-intl php8.1-soap php8.1-readline \
    composer mysql-client git unzip zip curl ca-certificates

# Node.js 20 LTS (required by Laravel Vite asset bundling)
curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
apt-get install -y nodejs

systemctl enable --now nginx
systemctl enable --now php8.1-fpm

log "System packages installed."

# ---------------------------------------------------------------
# 2. Download application source
# ---------------------------------------------------------------
if [[ -n "${"$"}APP_SOURCE_URL" ]]; then
  log "Downloading application source from ${"$"}APP_SOURCE_URL..."
  mkdir -p "${"$"}APP_DIR"

  if [[ "${"$"}APP_SOURCE_TYPE" == "git" ]] || [[ "${"$"}APP_SOURCE_URL" == *.git ]]; then
    git clone "${"$"}APP_SOURCE_URL" "${"$"}APP_DIR"
  else
    # Assume an HTTP(S) URL to a zip archive (e.g. S3 presigned URL)
    curl -fsSL "${"$"}APP_SOURCE_URL" -o /tmp/velstore.zip
    unzip -o /tmp/velstore.zip -d "${"$"}APP_DIR"
  fi

  cd "${"$"}APP_DIR"
  log "Application source ready at ${"$"}APP_DIR"
else
  log "No APP_SOURCE_URL provided; skipping application download."
fi

# ---------------------------------------------------------------
# 3. Environment configuration (.env)
# ---------------------------------------------------------------
if [[ -f "${"$"}APP_DIR/.env.example" ]]; then
  log "Configuring .env..."
  cp "${"$"}APP_DIR/.env.example" "${"$"}APP_DIR/.env"

  sed -i "s|^APP_ENV=.*|APP_ENV=${"$"}APP_ENV|" "${"$"}APP_DIR/.env"
  sed -i "s|^APP_URL=.*|APP_URL=${"$"}APP_URL|" "${"$"}APP_DIR/.env"
  sed -i "s|^DB_HOST=.*|DB_HOST=${"$"}DB_HOST|" "${"$"}APP_DIR/.env"
  sed -i "s|^DB_PORT=.*|DB_PORT=${"$"}DB_PORT|" "${"$"}APP_DIR/.env"
  sed -i "s|^DB_DATABASE=.*|DB_DATABASE=${"$"}DB_DATABASE|" "${"$"}APP_DIR/.env"
  sed -i "s|^DB_USERNAME=.*|DB_USERNAME=${"$"}DB_USERNAME|" "${"$"}APP_DIR/.env"
  sed -i "s|^DB_PASSWORD=.*|DB_PASSWORD=${"$"}DB_PASSWORD|" "${"$"}APP_DIR/.env"

  # Generate application key
  php "${"$"}APP_DIR/artisan" key:generate --force --no-interaction
  log ".env configured and APP_KEY generated."
fi

# ---------------------------------------------------------------
# 4. PHP dependencies (Composer)
# ---------------------------------------------------------------
if [[ -f "${"$"}APP_DIR/composer.json" ]]; then
  log "Installing PHP dependencies..."
  export COMPOSER_ALLOW_SUPERUSER=1
  cd "${"$"}APP_DIR"
  composer install --optimize-autoloader --no-dev --no-interaction
  log "PHP dependencies installed."
fi

# ---------------------------------------------------------------
# 5. Frontend assets (Vite)
# ---------------------------------------------------------------
if [[ -f "${"$"}APP_DIR/package.json" ]]; then
  log "Building frontend assets..."
  cd "${"$"}APP_DIR"
  npm install
  npm run build
  log "Frontend assets built."
fi

# ---------------------------------------------------------------
# 6. Database migrations (retry while RDS becomes ready)
# ---------------------------------------------------------------
if [[ -n "${"$"}DB_HOST" ]] && [[ -f "${"$"}APP_DIR/artisan" ]]; then
  log "Running database migrations (retrying if RDS is not ready yet)..."
  cd "${"$"}APP_DIR"
  for i in ${"$"}(seq 1 30); do
    if php artisan migrate --force --no-interaction 2>>"${"$"}LOG_FILE"; then
      log "Migrations completed."
      break
    fi
    log "Migration attempt ${"$"}i failed, retrying in 10 seconds..."
    sleep 10
  done
fi

# ---------------------------------------------------------------
# 7. Laravel caches and filesystem permissions
# ---------------------------------------------------------------
if [[ -f "${"$"}APP_DIR/artisan" ]]; then
  log "Caching Laravel configuration..."
  cd "${"$"}APP_DIR"
  php artisan config:cache --no-interaction 2>/dev/null || true
  php artisan route:cache --no-interaction 2>/dev/null || true
  php artisan view:cache --no-interaction 2>/dev/null || true
fi

chown -R www-data:www-data "${"$"}APP_DIR/storage" "${"$"}APP_DIR/bootstrap/cache"
chmod -R 775 "${"$"}APP_DIR/storage" "${"$"}APP_DIR/bootstrap/cache"
log "Permissions set."

# ---------------------------------------------------------------
# 8. Nginx site configuration (serves /var/www/velstore/public)
# ---------------------------------------------------------------
log "Configuring nginx..."
cat > /etc/nginx/sites-available/velstore <<'NGINXEOF'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;

    root /var/www/velstore/public;
    index index.php;

    add_header X-Frame-Options "SAMEORIGIN";
    add_header X-Content-Type-Options "nosniff";

    location / {
        try_files $uri $uri/ /index.php?$query_string;
    }

    location ~ \.php$ {
        fastcgi_pass unix:/run/php/php8.1-fpm.sock;
        fastcgi_param SCRIPT_FILENAME $realpath_root$fastcgi_script_name;
        include fastcgi_params;
    }

    location ~ /\.(?!well-known).* {
        deny all;
    }
}
NGINXEOF

ln -sf /etc/nginx/sites-available/velstore /etc/nginx/sites-enabled/velstore
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl reload nginx

log "===== Velstore deployment complete ====="
log "Website URL: ${"$"}APP_URL"
