# ЛР №3. Телеметрия eBPF: bpftrace → exporter → Prometheus → Grafana

## Что за работа
По заданию нужно снять счётчики eBPF с хоста, отдать их в Prometheus и показать в Grafana (Prometheus и Grafana работают в Docker). Решение — собственный экспортёр [`exporter.py`](exporter/exporter.py) на стандартной библиотеке Python, без `prometheus_client`, `node_exporter` и BCC.

## Как выполняется
- [`probes.bt`](exporter/probes.bt) считает tracepoints `sched_process_fork`, `sys_enter_execve`, `tcp_retransmit_skb`, `sys_enter_openat`; [`probes-x86.bt`](exporter/probes-x86.bt) добавляет page faults только на x86_64. Снимок печатается раз в секунду.
- `exporter.py` запускает `bpftrace -q -e ...`, разбирает накопительные счётчики и отдаёт их в формате Prometheus по `/metrics` (алиас `/telemetry`) на порту `9105`.
- Prometheus в Docker (порт `9091`, job `ebpf-exporter`) скрапит `host.docker.internal:9105/metrics`.
- Grafana в Docker (порт `3001`) с datasource `Prometheus` (`uid: prometheus`) показывает дашборд **eBPF Counters** (папка `Lab3`, UID `ebpf-counters`).

## Метрики
- `ebpf_forks_total`, `ebpf_execs_total`, `ebpf_page_faults_total{space="user|kernel"}`, `ebpf_tcp_retrans_total`, `ebpf_openat_total` — накопительные счётчики.
- `ebpf_probe_up` — gauge: `1`, если bpftrace запущен и отдаёт снимки, иначе `0`.
- `ebpf_last_snapshot_seconds` — gauge: unix-время последнего разобранного снимка.

## Установка

```bash
sudo mkdir -p /opt/ebpf-exporter
sudo cp exporter/probes.bt exporter/probes-x86.bt exporter/exporter.py /opt/ebpf-exporter/
sudo install -m 644 exporter/exporter.service /etc/systemd/system/exporter.service
sudo systemctl daemon-reload && sudo systemctl enable --now exporter.service
docker compose -f docker-compose.yml up -d
```

На хосте с `ufw`/`firewalld` разрешите TCP 9105 из подсети Docker (`sudo ufw allow from 172.16.0.0/12 to any port 9105 proto tcp`).

## Запуск и проверка

```bash
curl -s http://127.0.0.1:9105/metrics | grep ebpf_
curl -s http://127.0.0.1:9091/api/v1/targets
curl -s 'http://127.0.0.1:9091/api/v1/query?query=ebpf_forks_total'
bash scripts/load.sh 60
```

Grafana: `http://localhost:3001`, `admin` / `admin`, дашборд **eBPF Counters** (папка `Lab3`, UID `ebpf-counters`).
