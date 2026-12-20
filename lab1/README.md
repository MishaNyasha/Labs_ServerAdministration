# ЛР №1. Архивация каталога и выгрузка архива на FTP

## Что за работа
По заданию нужен shell-скрипт, который архивирует каталог и отправляет архив на первый доступный FTP-сервер в заданной сети; запуск должен работать из cron и systemd. Решение — [`backup.sh`](backup.sh) с окружением [`backup.env.example`](backup.env.example), юнитами [`backup.service`](backup.service)/[`backup.timer`](backup.timer) и [`backup.cron`](backup.cron).

## Как выполняется
- Аргументы: абсолютный существующий каталог и сеть в формате `IP/префикс` или `IP маска`; проверка октетов, маски и расчёт диапазона — на `awk` (допустимый префикс `/16`–`/32`).
- Архив собирается без полного пути: `( cd "$src_dir" && tar -cf - . ) | gzip -9`, имя `backup_<basename>_<epoch>.tar.gz`.
- Адреса перебираются по порядку; доступность FTP проверяется через bash `/dev/tcp` под `timeout`, загрузка — `curl --ftp-create-dirs` с логином и паролем во временном конфиге.
- Первый принявший сервер завершает работу; если никто не принял — архив остаётся в `/var/tmp`, код `3`. Коды: `0` — успех, `2` — аргументы, `3` — FTP, `4` — архивация. Логи идут с префиксом `[backup]`.

## Установка
Пути `/srv/data` и сеть `192.168.1.0/24` — примеры, поправьте их под себя. Пример конфигурации FTP-сервера — [`vsftpd.conf.example`](vsftpd.conf.example).

```bash
sudo useradd --system --no-create-home --shell /usr/sbin/nologin backup || true
sudo install -d -o backup -g backup /var/log/backup
sudo install -d /opt/lab1
sudo install -m 755 backup.sh /opt/lab1/backup.sh
sudo install -m 600 -o backup -g backup backup.env.example /etc/backup.env   # вписать пароль
sudo install -m 644 backup.cron /etc/cron.d/backup
sudo install -m 644 backup.service backup.timer /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now backup.timer
```

## Запуск и проверка

```bash
FTP_USER=backup FTP_PASS=secret bash backup.sh /srv/data 192.168.1.0/24
bash backup.sh ./data 192.168.1.0/24; echo "rc=$?"   # валидация аргументов -> 2
sudo systemctl start backup.service && journalctl -u backup.service -n 20
systemctl list-timers backup.timer
```
