#!/bin/bash
set -e

export DOCKER_BUILDKIT=1
export COMPOSE_DOCKER_CLI_BUILD=1

MODE=""
ACTION="deploy" # deploy | reboot
FORCE=false
FORCE_BUILD=false
TARGET_SERVICES=()

print_usage() {
    echo "Usage: $0 <mode> [services...] [options]"
    echo ""
    echo "Required mode (choose one):"
    echo "  prod              Deploy in production mode (docker-compose.prod.yml)"
    echo "  dev               Deploy in development mode (docker-compose.dev.yml)"
    echo ""
    echo "Optional services (for targeted build/restart):"
    echo "  backend, frontend, socket, queue, schedule"
    echo ""
    echo "Optional flags:"
    echo "  --reboot, -r      Fast reboot without rebuilding Docker images (refreshes Laravel cache & restarts containers)"
    echo "  --build, -b       Force image build in dev mode"
    echo "  --force, -f       Full reset: wipe all Docker volumes (DB, Redis, Storage) and run migrate:fresh"
    echo "  --help, -h        Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0 prod --reboot            # Fast prod restart without Docker build"
    echo "  $0 prod backend             # Rebuild & restart only backend/queue/schedule in prod"
    echo "  $0 prod                     # Incremental prod build + auto-prune Docker cache"
    echo "  $0 dev                      # Fast dev restart (code is mounted via volumes)"
    echo "  $0 dev --build              # Rebuild dev images (e.g. after Dockerfile/package changes)"
}

if [ $# -eq 0 ]; then
    echo "Error: deployment mode is required."
    echo ""
    print_usage
    exit 1
fi

for arg in "$@"; do
    case "$arg" in
        prod|dev)
            if [ -n "$MODE" ] && [ "$MODE" != "$arg" ]; then
                echo "Error: cannot specify both 'prod' and 'dev' modes."
                exit 1
            fi
            MODE="$arg"
            ;;
        --reboot|-r)
            ACTION="reboot"
            ;;
        --build|-b)
            FORCE_BUILD=true
            ;;
        --force|-f)
            FORCE=true
            ;;
        --help|-h)
            print_usage
            exit 0
            ;;
        backend|frontend|socket|queue|schedule|db|redis|elasticsearch|mailpit)
            TARGET_SERVICES+=("$arg")
            ;;
        *)
            echo "Error: unknown argument '$arg'."
            echo ""
            print_usage
            exit 1
            ;;
    esac
done

if [ -z "$MODE" ]; then
    echo "Error: required deployment mode ('prod' or 'dev') was not specified."
    echo ""
    print_usage
    exit 1
fi

ensure_app_key() {
    local env_file=".env"

    if [ ! -f "$env_file" ]; then
        if [ -f ".env.example" ]; then
            cp .env.example "$env_file"
            echo "Created .env from .env.example"
        else
            touch "$env_file"
        fi
    fi

    if [ "$FORCE" = true ]; then
        echo "Force wipe: generating brand new APP_KEY..."
        sed -i '/^APP_KEY=/d' "$env_file"
    fi

    if ! grep -qE '^APP_KEY=.+' "$env_file" 2>/dev/null; then
        echo "APP_KEY is missing or empty. Generating secure 256-bit key..."
        local new_key="base64:$(openssl rand -base64 32)"

        if grep -q '^APP_KEY=' "$env_file" 2>/dev/null; then
            sed -i "s|^APP_KEY=.*|APP_KEY=${new_key}|" "$env_file"
        else
            echo "APP_KEY=${new_key}" >> "$env_file"
        fi
        echo "APP_KEY generated and saved to root .env!"
    fi
}

if [ "$FORCE" = true ]; then
    echo "=============================================================="
    echo "  [WARNING] FORCE MODE ACTIVATED ($MODE)!"
    echo "  This action will:"
    echo "    - Stop and remove all containers"
    echo "    - DELETE ALL DOCKER VOLUMES (Database, Storage, Redis data will be WIPED)"
    echo "    - Wipe and recreate the database schema (migrate:fresh)"
    echo "=============================================================="
    read -rp "Are you absolutely sure you want to proceed? [y/N]: " CONFIRMATION
    case "$CONFIRMATION" in
        [yY][eE][sS]|[yY])
            echo "Confirmation received. Proceeding with clean reset..."
            ;;
        *)
            echo "Operation cancelled by user."
            exit 0
            ;;
    esac
fi

ensure_app_key

setup_storage_links() {
    echo "Configuring storage permissions, directories, and links..."

    if [ "$MODE" = "dev" ]; then
        docker exec -u 0 tetrone_backend sh -c "
            mkdir -p \
                /var/www/storage/app/public \
                /var/www/storage/app/private \
                /var/www/storage/framework/views \
                /var/www/storage/framework/cache \
                /var/www/storage/framework/sessions \
                /var/www/storage/logs \
                /var/www/bootstrap/cache && \
            rm -f /var/www/bootstrap/cache/*.php && \
            chmod -R 777 /var/www/storage /var/www/bootstrap/cache && \
            rm -rf /var/www/public/storage && \
            php artisan storage:link --force
        "
    else
        docker exec -u 0 tetrone_backend sh -c "
            mkdir -p \
                /var/www/storage/app/public \
                /var/www/storage/app/private \
                /var/www/storage/framework/views \
                /var/www/storage/framework/cache \
                /var/www/storage/framework/sessions \
                /var/www/storage/logs \
                /var/www/bootstrap/cache && \
            chown -R www-data:www-data /var/www/storage /var/www/bootstrap/cache && \
            chmod -R 775 /var/www/storage /var/www/bootstrap/cache && \
            rm -rf /var/www/public/storage && \
            php artisan storage:link --force
        "
    fi
}

cleanup_docker_cache() {
    echo "Cleaning up dangling Docker images and excess BuildKit cache (keeping max 2GB)..."
    docker image prune -f >/dev/null 2>&1 || true
    docker builder prune -f --keep-storage=2GB >/dev/null 2>&1 || true
}

# ================= PRODUCTION =================
if [ "$MODE" = "prod" ]; then
    COMPOSE_FILE="docker-compose.prod.yml"

    if [ "$ACTION" = "reboot" ] && [ "$FORCE" = false ]; then
        echo "REBOOTING PRODUCTION CONTAINERS (NO BUILD)..."
        if [ ${#TARGET_SERVICES[@]} -gt 0 ]; then
            docker compose -f "$COMPOSE_FILE" up -d --no-build "${TARGET_SERVICES[@]}"
            docker compose -f "$COMPOSE_FILE" restart "${TARGET_SERVICES[@]}"
        else
            docker compose -f "$COMPOSE_FILE" up -d --no-build --remove-orphans
            docker compose -f "$COMPOSE_FILE" restart backend queue schedule socket frontend
        fi
    else
        echo "RUNNING PRODUCTION DEPLOYMENT..."
        if [ "$FORCE" = true ]; then
            echo "Destroying production containers and wiping volumes..."
            docker compose -f "$COMPOSE_FILE" down -v --remove-orphans
            docker compose -f "$COMPOSE_FILE" build --no-cache --parallel "${TARGET_SERVICES[@]}"
        else
            echo "Building production images incrementally (with layer cache)..."
            docker compose -f "$COMPOSE_FILE" build --parallel "${TARGET_SERVICES[@]}"
        fi

        echo "Starting production containers..."
        if [ ${#TARGET_SERVICES[@]} -gt 0 ]; then
            # queue and schedule share tetrone-backend:prod image
            if [[ " ${TARGET_SERVICES[*]} " =~ " backend " ]]; then
                docker compose -f "$COMPOSE_FILE" up -d --no-build "${TARGET_SERVICES[@]}" queue schedule
            else
                docker compose -f "$COMPOSE_FILE" up -d --no-build "${TARGET_SERVICES[@]}"
            fi
        else
            docker compose -f "$COMPOSE_FILE" up -d --no-build --remove-orphans
        fi
    fi

    echo "Waiting for backend container to become ready..."
    until docker exec tetrone_backend php -v >/dev/null 2>&1; do
        sleep 1
    done

    setup_storage_links

    if [ "$FORCE" = true ]; then
        MIGRATE_CMD="migrate:fresh --force"
    else
        MIGRATE_CMD="migrate --force"
    fi

    echo "Running migrations and refreshing Laravel production cache..."
    docker exec tetrone_backend sh -c "
        php artisan ${MIGRATE_CMD} && \
        php artisan optimize:clear && \
        php artisan optimize
    "
    docker exec tetrone_queue php artisan queue:restart >/dev/null 2>&1 || true

    if [ "$ACTION" != "reboot" ]; then
        cleanup_docker_cache
    fi

    echo "Production ${ACTION} completed successfully!"

# ================= DEVELOPMENT =================
elif [ "$MODE" = "dev" ]; then
    echo "RUNNING IN DEVELOPMENT MODE ($ACTION)..."
    if [ -f "docker-compose.dev.yml" ]; then
        COMPOSE_FILE="docker-compose.dev.yml"
    else
        COMPOSE_FILE="docker-compose.yml"
    fi

    rm -f tetrone-backend/bootstrap/cache/*.php 2>/dev/null || true

    if [ "$FORCE" = true ]; then
        echo "Destroying development containers and wiping volumes..."
        docker compose -f "$COMPOSE_FILE" down -v --remove-orphans
        docker compose -f "$COMPOSE_FILE" build --no-cache --parallel
    elif [ "$FORCE_BUILD" = true ]; then
        echo "Building development images..."
        docker compose -f "$COMPOSE_FILE" build --parallel "${TARGET_SERVICES[@]}"
    fi

    if [ ! -f "tetrone-backend/vendor/autoload.php" ]; then
        echo "Vendor not found. Installing Composer dependencies for dev..."
        rm -rf tetrone-backend/public/storage

        docker compose -f "$COMPOSE_FILE" run --rm --no-deps backend sh -c "
            git config --global --add safe.directory /var/www && \
            composer install --prefer-dist --no-interaction --no-scripts && \
            composer dump-autoload --optimize --no-scripts
        "
    fi

    echo "Starting/restarting development containers (without rebuilding)..."
    if [ ${#TARGET_SERVICES[@]} -gt 0 ]; then
        docker compose -f "$COMPOSE_FILE" up -d --no-build "${TARGET_SERVICES[@]}"
        docker compose -f "$COMPOSE_FILE" restart "${TARGET_SERVICES[@]}"
    else
        docker compose -f "$COMPOSE_FILE" up -d --no-build --remove-orphans
        if [ "$ACTION" = "reboot" ]; then
            docker compose -f "$COMPOSE_FILE" restart backend queue schedule socket frontend
        fi
    fi

    echo "Waiting for backend container to become ready..."
    until docker exec tetrone_backend php -v >/dev/null 2>&1; do
        sleep 1
    done

    setup_storage_links

    echo "Discovering packages and clearing dev caches (caching disabled in dev)..."
    docker exec tetrone_backend sh -c "
        php artisan package:discover --ansi && \
        php artisan optimize:clear
    "
    docker exec tetrone_queue php artisan queue:restart >/dev/null 2>&1 || true

    echo "Running database setup..."
    if [ "$FORCE" = true ]; then
        docker exec tetrone_backend php artisan migrate:fresh
    else
        docker exec tetrone_backend php artisan migrate
    fi

    if [ "$FORCE" = true ] || [ "$FORCE_BUILD" = true ]; then
        cleanup_docker_cache
    fi

    echo "Development environment is ready! Caching is disabled."
fi