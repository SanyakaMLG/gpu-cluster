# GPU-кластер Kubernetes — лабораторная работа

Развёртывание single-node Kubernetes-кластера с NVIDIA Tesla T4, GPU Operator и тремя режимами совместного использования GPU (**exclusive / time-slicing / MPS**), с мониторингом (Prometheus + Grafana + DCGM) и бенчмарками.

Полный пошаговый runbook: **[REPORT.md](REPORT.md)**.

---

## Что в репозитории

```
.
├── REPORT.md                      # Отчет + runbook
├── README.md                      # навигация
├── k8s-gpu-lab/
│   ├── manifests/
│   │   └── namespace.yaml          # namespace gpu-lab
│   ├── gpu-lab/
│   │   ├── device-plugin-sharing-config.yaml    # CRD/ConfigMap: профили default / time-slicing / MPS
│   │   ├── jupyterlab.yaml                      # проверка GPU через JupyterLab
│   │   ├── dcgm-servicemonitor.yaml             # ручной ServiceMonitor для DCGM
│   │   ├── torch-benchmark-exclusive.yaml       # YAML ML Task: matmul, nvidia.com/gpu:1
│   │   ├── torch-benchmark-shared.yaml          # YAML ML Task: matmul, nvidia.com/gpu.shared:1
│   │   └── dra-gpu-demo.yaml                    # DRA: ResourceClaimTemplate + Pod (resource.k8s.io/v1)
│   ├── slurm/                       # Slurm: конфиги + GPU-задача
│   │   ├── slurm.conf                           # single-node, GresTypes=gpu, Gres=gpu:1
│   │   ├── gres.conf                            # Name=gpu File=/dev/nvidia0
│   │   ├── gpu-job.sbatch                       # sbatch --gres=gpu:1: nvidia-smi + torch
│   │   └── gpu_bench.py                         # matmul-бенчмарк для Slurm-задачи
│   └── logs/                       # логи всех этапов + dra.log, slurm.log
└── screenshots/                    # скриншоты Grafana
```

---

### Основная часть

| Критерий | Где смотреть |
|---|---|
| **Отчёт с воспроизведением действий** | [REPORT.md](REPORT.md) — 15 этапов + 2 бонуса, с командами и выводом |
| **YAML ML Task + Log + Grafana** — exclusive | манифест [`torch-benchmark-exclusive.yaml`](k8s-gpu-lab/gpu-lab/torch-benchmark-exclusive.yaml), логи [`11-exclusive.log`](k8s-gpu-lab/logs/11-exclusive.log), [`11-exclusive-metrics.log`](k8s-gpu-lab/logs/11-exclusive-metrics.log), скриншоты [`exclusive_grafana_pt1.jpg`](screenshots/exclusive_grafana_pt1.jpg), [`_pt2.jpg`](screenshots/exclusive_grafana_pt2.jpg) |
| **CRD TimeSlicing + YAML ML Task + Log + Grafana** | CRD/конфиг [`device-plugin-sharing-config.yaml`](k8s-gpu-lab/gpu-lab/device-plugin-sharing-config.yaml) (профиль `t4-timeslicing-4`), манифест [`torch-benchmark-shared.yaml`](k8s-gpu-lab/gpu-lab/torch-benchmark-shared.yaml), метрики [`12-timeslicing-metrics.log`](k8s-gpu-lab/logs/12-timeslicing-metrics.log), результаты бенчмарка в [REPORT.md — этап 12](REPORT.md), скриншоты [`timeslicing_pt1.jpg`](screenshots/timeslicing_pt1.jpg), [`_pt2.jpg`](screenshots/timeslicing_pt2.jpg) |
| **CRD MPS + YAML ML Task + Log + Grafana** | CRD/конфиг [`device-plugin-sharing-config.yaml`](k8s-gpu-lab/gpu-lab/device-plugin-sharing-config.yaml) (профиль `t4-mps-4`), манифест [`torch-benchmark-shared.yaml`](k8s-gpu-lab/gpu-lab/torch-benchmark-shared.yaml), логи [`13-mps-results.log`](k8s-gpu-lab/logs/13-mps-results.log), [`13-mps-metrics.log`](k8s-gpu-lab/logs/13-mps-metrics.log), [`13-mps-daemon.log`](k8s-gpu-lab/logs/13-mps-daemon.log), скриншоты [`mps_pt1.jpg`](screenshots/mps_pt1.jpg), [`_pt2.jpg`](screenshots/mps_pt2.jpg) |
| **Объяснение, почему такие данные** | [REPORT.md — этап 14](REPORT.md) (сравнение + ответы на вопросы) |

### Бонусная часть

| Бонус | Где смотреть |
|---|---|
| **Исследование DRA** (NVIDIA DRA driver на k8s 1.34, ResourceClaim → Tesla T4) | [REPORT.md — Приложение A: DRA](REPORT.md) · лог [`16-dra.log`](k8s-gpu-lab/logs/16-dra.log) · манифест [`dra-gpu-demo.yaml`](k8s-gpu-lab/gpu-lab/dra-gpu-demo.yaml) |
| **Кластер на Slurm** (single-node Slurm + GPU GRES, sbatch на Tesla T4) | [REPORT.md — Приложение B: Slurm](REPORT.md) · лог [`17-slurm.log`](k8s-gpu-lab/logs/17-slurm.log) · конфиги [`slurm/`](k8s-gpu-lab/slurm/) ([`slurm.conf`](k8s-gpu-lab/slurm/slurm.conf), [`gres.conf`](k8s-gpu-lab/slurm/gres.conf), [`gpu-job.sbatch`](k8s-gpu-lab/slurm/gpu-job.sbatch)) |

---

## Краткие результаты бенчмарков

Бенчмарк во всех режимах одинаков: matmul `8192×8192` fp32, 200 шагов (+10 warmup), Tesla T4.

| Режим | Задач на GPU | avg_step/задача | TFLOPS/задача | sum TFLOPS | FB суммарно |
|---|---|---|---|---|---|
| **Exclusive** | 1 | 0.2615 c | 4.20 | 4.20 | 1160 MiB |
| **Time-slicing** | 4 | 1.324 c | 0.83 | 3.32 | 4634 MiB |
| **MPS** | 4 | 1.742 c | 0.63 | 2.52 | 4422 MiB |

**Вывод:** для одной тяжёлой задачи — exclusive; для множества лёгких/простаивающих — time-slicing или MPS (повышают плотность, но не ускоряют). На этой плотной нагрузке time-slicing обогнал MPS из-за квоты MPS 25 % SM на реплику.

---

## Окружение

| Компонент | Версия |
|---|---|
| GPU | NVIDIA Tesla T4 (Turing, CC 7.5, 16 GB) |
| ОС | Ubuntu 22.04.5 LTS (kernel 5.15) |
| Kubernetes | v1.34.8 (kubeadm, single-node) |
| Container runtime | containerd 2.2.1 |
| CNI | Flannel |
| GPU Operator | v25.10.1 (driver 580.105.08, CUDA 13.0) |
| Мониторинг | kube-prometheus-stack 86.0.1 + DCGM exporter |
