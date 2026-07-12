## Portainer Stack Details

```yaml
networks:
  app-net:
    driver: bridge

services:
  nginx:
    image: nginx:1.27
    container_name: nginx
    ports:
      - "9445:80"
    volumes:
      - nginx-data:/etc/nginx/conf.d:ro
    extra_hosts:
      - "host.docker.internal:host-gateway"
    restart: unless-stopped
    networks: # 加入公共网桥
      - app-net

  mysql:
    image: mysql:8.4
    container_name: mysql8
    ports:
      - "3306:3306"
    environment:
      MYSQL_ROOT_PASSWORD: 123456
    volumes:
      - mysql-data:/var/lib/mysql
    restart: unless-stopped
    networks:
      - app-net
    command:
      --character-set-server=utf8mb4
      --collation-server=utf8mb4_unicode_ci

  redis:
    image: redis:7.4
    container_name: redis7
    ports:
      - "6379:6379"
    command: redis-server --appendonly yes
    volumes:
      - redis-data:/data
    restart: unless-stopped
    networks: # 加入公共网桥
      - app-net

volumes:
  mysql-data:
  redis-data:
  nginx-data:
```