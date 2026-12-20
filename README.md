# ПопонинМА ИКС-23-1Б
## Администрирование серверов — лабораторные работы

Три работы по администрированию Linux: резервное копирование на FTP, сравнение polling (`ps`) с eBPF (`bpftrace`) и конвейер телеметрии eBPF → Prometheus → Grafana. Исходное задание — [`Задание.txt`](Задание.txt).

- **lab1** — [`backup.sh`](lab1/backup.sh) архивирует каталог в `.tar.gz` и выгружает его на первый доступный FTP-сервер в подсети; запуск из cron и systemd.
- **lab2** — сравнение [`count_ps.sh`](lab2/count_ps.sh) (опрос `ps` раз в 0.1 с) и `bpftrace` на `sched_process_fork` (карта `@fork_count`).
- **lab3** — [`exporter.py`](lab3/exporter/exporter.py) запускает `bpftrace` и отдаёт счётчики по `/metrics` (порт `9105`), Prometheus и Grafana в Docker показывают дашборд **eBPF Counters**.

## Работы

| Работа | Каталог | Файлы | Запуск |
| --- | --- | --- | --- |
| ЛР №1. Резервное копирование на FTP | [`lab1/`](lab1/README.md) | [`backup.sh`](lab1/backup.sh), [`backup.service`](lab1/backup.service), [`backup.timer`](lab1/backup.timer), [`backup.cron`](lab1/backup.cron), [`backup.env.example`](lab1/backup.env.example), [`vsftpd.conf.example`](lab1/vsftpd.conf.example) | `FTP_USER=backup FTP_PASS=secret bash lab1/backup.sh /srv/data 192.168.1.0/24`; `sudo systemctl enable --now backup.timer` |
| ЛР №2. Polling против eBPF | [`lab2/`](lab2/README.md) | [`count_ps.sh`](lab2/count_ps.sh), [`spawn_processes.sh`](lab2/spawn_processes.sh), [`compare.sh`](lab2/compare.sh) | `sudo bash lab2/compare.sh --idle 8`; `sudo bash lab2/compare.sh --load 8` |
| ЛР №3. Телеметрия eBPF | [`lab3/`](lab3/README.md) | [`exporter/exporter.py`](lab3/exporter/exporter.py), [`exporter/probes.bt`](lab3/exporter/probes.bt), [`exporter/exporter.service`](lab3/exporter/exporter.service), [`docker-compose.yml`](lab3/docker-compose.yml), [`prometheus/prometheus.yml`](lab3/prometheus/prometheus.yml), [`scripts/load.sh`](lab3/scripts/load.sh) | `sudo systemctl enable --now exporter.service`; `docker compose -f lab3/docker-compose.yml up -d`; `curl -s http://127.0.0.1:9105/metrics \| grep ebpf_` |

Подробности — в README каждого каталога: [`lab1/README.md`](lab1/README.md), [`lab2/README.md`](lab2/README.md), [`lab3/README.md`](lab3/README.md).
