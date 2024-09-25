# DOCKER + NGINX + LARAVEL + PHP 8.3

### PHP Upgrade Notes
1. Update the `PHP_VERSION` variable declaration from `setup.sh line 6`
2. Update the PHP version used in the `conf/supervisor/supervisord.conf line 17`
3. Update the PHP version used in the `conf/nginx/sites-enabled/default line 25`
4. Update the PHP version used in the `Dockerfile line 16`
5. Update the PHP version docker image tag used in the `build.sh line 6`
