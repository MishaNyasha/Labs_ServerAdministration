# ЛР №2. Polling (`ps`) против eBPF (`bpftrace`)

## Что за работа
Нужно на практике показать, что polling через `ps` пропускает короткоживущие процессы, а eBPF (`bpftrace`) видит каждый форк в ядре. Решение сравнивает [`count_ps.sh`](count_ps.sh) (опрос раз в 0.1 с) и однострочник bpftrace на `tracepoint:sched:sched_process_fork`.

## Как выполняется
- [`count_ps.sh`](count_ps.sh) в цикле снимает `ps -eo pid=,comm=`, отбрасывает ядерные потоки (`awk '$2 !~ /^\[/ {print $1}'`) и печатает `duration=... snapshots=... unique_pids=... total_observations=...`.
- Однострочник bpftrace считает форки в карте `@fork_count`: `tracepoint:sched:sched_process_fork { @fork_count = count(); }`; окно ограничивает `interval:s:N { exit(); }`.
- [`compare.sh`](compare.sh) запускает bpftrace в фоне, ждёт `Attaching`, параллельно запускает `count_ps.sh` и (в `--load`) генератор [`spawn_processes.sh`](spawn_processes.sh) с пачками `/bin/true`, затем считает пропуски `(bpf - unique_pids) / bpf * 100`.
- Результаты: `results/idle.ps`, `results/idle.bpf`, `results/load.ps`, `results/load.bpf`.

## Установка
Требуются `bash`, `ps`, `bpftrace` и root для eBPF.

```bash
sudo apt install bpftrace    # или пакет из репозитория дистрибутива
sudo bpftrace -l 'tracepoint:sched:sched_process_fork'
```

## Запуск и проверка

```bash
sudo bash lab2/compare.sh --idle 8
sudo bash lab2/compare.sh --load 8
bash lab2/count_ps.sh 8
```
