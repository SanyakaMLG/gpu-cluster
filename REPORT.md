# Отчёт и runbook: Развёртывание GPU-кластера Kubernetes

---

## Краткие сведения о стенде (deliverable: параметры VM + GPU)

| Параметр | Значение |
|---|---|
| Хост (hostname) | `epd7knd5943oeke7n9i9` |
| OS | Ubuntu 22.04.5 LTS (jammy), kernel `5.15.0-157-generic` |
| Архитектура | x86_64 |
| vCPU | 8 |
| RAM | 31 GiB (~32 GB) |
| Диск | 97 GB (root `/dev/vda1`), ~73 GB свободно |
| GPU | **NVIDIA Tesla T4** (TU104GL, PCI `8b:00.0`) |
| GPU память | 15360 MiB (~15 GB) |
| Compute capability | 7.5 (family Turing) |
| MIG | недоступен на T4 |
| Internal IP | 10.129.0.20 |

### Целевые версии ПО

| Компонент | Версия |
|---|---|
| Kubernetes (kubeadm/kubelet/kubectl) | 1.34.x |
| Container runtime | containerd |
| CNI | Flannel (pod CIDR 10.244.0.0/16) |
| Helm | 3.x |
| NVIDIA GPU Operator | v25.10.1 |
| NVIDIA driver | 580.105.08 (ставится driver-контейнером оператора) |
| CUDA runtime (на ноде) | 13.0 |
| CUDA (образ бенчмарка) | 12.4.1 |
| kube-prometheus-stack | chart 86.0.1 (app v0.91.0) |

---

## Структура файлов лаборатории

Манифесты лежат в `~/k8s-gpu-lab/` на VM и продублированы в репозитории:

```
.
├── REPORT.md                       # этот отчёт + runbook
├── README.md                       # навигация по репозиторию + карта деливераблов
├── k8s-gpu-lab/
│   ├── manifests/
│   │   └── namespace.yaml                      # namespace gpu-lab
│   ├── gpu-lab/
│   │   ├── device-plugin-sharing-config.yaml   # ConfigMap: профили default / t4-timeslicing-4 / t4-mps-4
│   │   ├── jupyterlab.yaml                     # Deployment+Service JupyterLab (проверка GPU)
│   │   ├── dcgm-servicemonitor.yaml            # ручной ServiceMonitor для DCGM;
│   │   ├── torch-benchmark-exclusive.yaml      # Job: matmul-бенчмарк, nvidia.com/gpu:1
│   │   └── torch-benchmark-shared.yaml         # Job: matmul-бенчмарк, nvidia.com/gpu.shared:1
│   └── logs/                        # логи всех этапов (teardown, init, бенчмарки, метрики)
└── screenshots/                     # скриншоты Grafana (добавляются вручную)
```

---

## Этап 1. Подготовка файлов

```bash
# на локальной машине, из корня проекта
scp -r gpu-lab manifests user@IP:/home/user/k8s-gpu-lab/

# на VM
cd ~/k8s-gpu-lab
```

Файлы на VM, рабочее окружение готово.

---

## Этап 2. Подготовка операционной системы

### 2.1. Проверка наличия NVIDIA-пакетов

```bash
dpkg -l | egrep 'nvidia|libnvidia|cuda' || true
lsmod | grep nvidia || true
which nvidia-smi || true
```

### 2.2. Удаление старых компонентов (teardown)

```bash
helm uninstall gpu-operator -n gpu-operator --wait --timeout 3m
helm uninstall monitoring   -n monitoring   --wait --timeout 3m

sudo systemctl stop kubelet containerd
sudo systemctl disable kubelet containerd
sudo kubeadm reset -f

sudo apt-mark unhold kubelet kubeadm kubectl
sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y \
  kubelet kubeadm kubectl kubernetes-cni containerd containerd.io
sudo apt-get autoremove -y --purge
sudo apt-get autoclean

sudo rm -rf /etc/kubernetes /var/lib/kubelet /var/lib/etcd \
  /var/lib/cni /etc/cni /opt/cni /var/run/kubernetes \
  /var/lib/containerd /etc/containerd /run/flannel ~/.kube

sudo ip link delete cni0 2>/dev/null; sudo ip link delete flannel.1 2>/dev/null
```

Пакеты `containerd`, `kubeadm 1.34.8`, `kubectl 1.34.8`, `kubelet 1.34.8`, `kubernetes-cni 1.7.1` удалены, освобождено ~396 MB.

### 2.3. Отключение swap и kernel-параметры

```bash
sudo swapoff -a
sudo sed -ri '/\sswap\s/s/^#?/#/' /etc/fstab

cat <<'EOF' | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
EOF
sudo modprobe overlay
sudo modprobe br_netfilter

cat <<'EOF' | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF
sudo sysctl --system

sudo reboot now
```

Система очищена от старых NVIDIA/Kubernetes компонентов, настроены kernel-параметры, swap отключён, выполнена перезагрузка.

---

## Этап 3. Установка containerd

```bash
sudo apt-get update
sudo apt-get install -y containerd apt-transport-https ca-certificates curl gpg jq

sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

sudo systemctl restart containerd
sudo systemctl enable containerd
```

Проверка:

```
$ sudo grep SystemdCgroup /etc/containerd/config.toml
            SystemdCgroup = true
$ containerd --version
containerd github.com/containerd/containerd/v2 2.2.1
$ systemctl is-active containerd
active
```

Установлен и запущен containerd 2.2.1, включён `SystemdCgroup = true`.

---

## Этап 4. Установка Kubernetes 1.34

```bash
sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.34/deb/Release.key | \
  sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.34/deb/ /' | \
  sudo tee /etc/apt/sources.list.d/kubernetes.list

sudo apt-get update
sudo apt-get install -y kubelet kubeadm kubectl
sudo apt-mark hold kubelet kubeadm kubectl
```

Проверка версий:

```
$ kubeadm version
kubeadm version: ... GitVersion:"v1.34.8" ...
$ kubectl version --client
Client Version: v1.34.8
$ kubelet --version
Kubernetes v1.34.8
```

Установлены kubeadm, kubelet, kubectl **v1.34.8**, пакеты в hold.

---

## Этап 5. Инициализация кластера

```bash
sudo kubeadm init --pod-network-cidr=10.244.0.0/16
```

Фрагмент вывода: `Your Kubernetes control-plane has initialized successfully!` Все компоненты прошли health-check (apiserver/controller-manager/scheduler healthy).

Настройка kubectl и снятие taint:

```bash
mkdir -p "$HOME/.kube"
sudo cp -i /etc/kubernetes/admin.conf "$HOME/.kube/config"
sudo chown "$(id -u):$(id -g)" "$HOME/.kube/config"

kubectl taint nodes --all node-role.kubernetes.io/control-plane-
```

Установка CNI Flannel:

```bash
kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml
```

После старта Flannel узел перешёл в `Ready`.

Кластер запущен, нода Ready, сеть Flannel работает.

---

## Этап 6. Установка Helm

```bash
curl -fsSL -o get_helm.sh https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3
chmod 700 get_helm.sh
./get_helm.sh
helm version    # v3.21.0
```

Установлен Helm v3.21.0.

---

## Этап 7. Установка NVIDIA GPU Operator

Создание namespace с privileged Pod Security:

```bash
kubectl create namespace gpu-operator
kubectl label --overwrite namespace gpu-operator pod-security.kubernetes.io/enforce=privileged
```

ConfigMap с профилями GPU sharing (`gpu-lab/device-plugin-sharing-config.yaml`): профили `default`, `t4-timeslicing-4`, `time-slicing-4`, `t4-mps-4`.

```bash
kubectl apply -f gpu-lab/device-plugin-sharing-config.yaml
```

Установка оператора (driver-контейнер ставит драйвер сам, вручную NVIDIA не ставим):

```bash
helm repo add nvidia https://helm.ngc.nvidia.com/nvidia
helm repo update

helm install gpu-operator nvidia/gpu-operator \
  -n gpu-operator \
  --version=v25.10.1 \
  --set driver.enabled=true \
  --set driver.version=580.105.08 \
  --set toolkit.enabled=true \
  --set dcgmExporter.enabled=true \
  --set devicePlugin.config.name=device-plugin-config \
  --set devicePlugin.config.default=default

kubectl get pods -n gpu-operator -w
```

Проверка, что Kubernetes видит GPU-ресурс:

```bash
NODE="$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')"
kubectl describe node "$NODE" | sed -n '/Capacity:/,/Allocatable:/p'
# ожидается: nvidia.com/gpu: 1
```

Проверка `nvidia-smi` из driver daemonset:

```bash
kubectl exec -n gpu-operator ds/nvidia-driver-daemonset -- nvidia-smi
```

**Результат проверки:**

```
$ kubectl describe node $NODE | sed -n '/Capacity:/,/Allocatable:/p'
Capacity:
  cpu:                8
  memory:             32861532Ki
  nvidia.com/gpu:     1
  pods:               110

$ kubectl exec -n gpu-operator ds/nvidia-driver-daemonset -- nvidia-smi
+-----------------------------------------------------------------------------------------+
| NVIDIA-SMI 580.105.08             Driver Version: 580.105.08     CUDA Version: 13.0     |
|   0  Tesla T4   On  | 00000000:8B:00.0 Off |  N/A 36C  P8  14W/70W | 0MiB/15360MiB | 0% |
+-----------------------------------------------------------------------------------------+

$ kubectl logs -n gpu-operator -l app=nvidia-cuda-validator
cuda workload validation is successful
```

Pods оператора:

```
gpu-feature-discovery-rxhwc                      2/2  Running
gpu-operator-7569f8b499-vmvsg                    1/1  Running
gpu-operator-node-feature-discovery-*            1/1  Running (master/worker/gc)
nvidia-container-toolkit-daemonset-xfjx7         1/1  Running
nvidia-cuda-validator-6kpq2                      0/1  Completed
nvidia-dcgm-exporter-shpwm                       1/1  Running
nvidia-device-plugin-daemonset-86qz2             2/2  Running
nvidia-driver-daemonset-pzwbj                    1/1  Running
nvidia-operator-validator-w944h                  1/1  Running
```

**Зафиксированные версии:**

| Параметр | Значение |
|---|---|
| GPU Operator | v25.10.1 |
| NVIDIA driver | 580.105.08 |
| CUDA (драйвер ноды) | 13.0 |
| GPU product | Tesla-T4 |
| GPU память | 15360 MiB |
| Compute capability | 7.5 (Turing) |
| sharing-strategy (по умолчанию) | none (exclusive) |

Kubernetes видит `nvidia.com/gpu`, драйвер и плагины настроены оператором автоматически.

---

## Этап 8. Подготовка namespace для workload

```bash
kubectl apply -f manifests/namespace.yaml
kubectl get namespace gpu-lab
# gpu-lab   Active
```

Создан namespace `gpu-lab`.

---

## Этап 9. Проверка GPU через JupyterLab

```bash
kubectl apply -f gpu-lab/jupyterlab.yaml
kubectl wait --for=condition=Ready pod -l app=jupyterlab -n gpu-lab --timeout=300s
```

Для интерактивного доступа:

```bash
# на VM
kubectl port-forward -n gpu-lab svc/jupyterlab 8888:8888
# с локального ПК
ssh -L 8888:localhost:8888 user@IP
# браузер: http://localhost:8888/lab?token=gpu-lab-token
```

Проверка PyTorch GPU:

```python
import torch
print(torch.__version__)            # 2.5.1+cu124
print(torch.cuda.is_available())    # True
print(torch.cuda.get_device_name(0))# Tesla T4
print(torch.version.cuda)           # 12.4  (CUDA toolkit внутри контейнера PyTorch)
```

Вывод `nvidia-smi` из pod:

```
NVIDIA-SMI 580.105.08   Driver Version: 580.105.08   CUDA Version: 13.0
0  Tesla T4  On | 00000000:8B:00.0 Off | N/A 30C P8 14W/70W | 0MiB/15360MiB | 0% Default
```

После проверки JupyterLab удалён, чтобы освободить GPU:

```bash
kubectl delete deployment jupyterlab -n gpu-lab
```

Внутри pod доступна GPU, `torch.cuda.is_available() = True`, устройство Tesla T4.

---

## Этап 10. Установка мониторинга

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
kubectl create namespace monitoring
helm install monitoring prometheus-community/kube-prometheus-stack -n monitoring
```

Теперь нужно подключить DCGM exporter к Prometheus.

GPU Operator постоянно пересобирает свой сервис и снимает с него чужие метки, поэтому отдельный ServiceMonitor с навешиванием метки monitor=dcgm на сервис nvidia-dcgm-exporter периодически терял бэкенд и Prometheus переставал собирать метрики. Надёжнее оказалось включить встроенный ServiceMonitor самого оператора через ClusterPolicy: оператор сам его создаёт и поддерживает, метки никуда не деваются. А поскольку kube-prometheus-stack выбирает ServiceMonitor по метке release: monitoring, её надо добавить в additionalLabels.

```bash
kubectl patch clusterpolicy cluster-policy --type=merge -p '{
  "spec": {"dcgmExporter": {"serviceMonitor": {
      "enabled": true,
      "interval": "5s",
      "additionalLabels": {"release": "monitoring"}
  }}}}'

# проверяем, что ServiceMonitor создан оператором и помечен release=monitoring
kubectl get servicemonitor nvidia-dcgm-exporter -n gpu-operator \
  -o custom-columns=NAME:.metadata.name,RELEASE:.metadata.labels.release,INT:.spec.endpoints[0].interval
# NAME                   RELEASE      INT
# nvidia-dcgm-exporter   monitoring   5s
```

Доступ к Grafana:

```bash
# на VM
kubectl port-forward -n monitoring svc/monitoring-grafana 3000:80
# с локального ПК
ssh -L 3000:localhost:3000 user@IP
# браузер: http://localhost:3000  (логин admin)

# пароль admin:
kubectl get secret -n monitoring monitoring-grafana \
  -o jsonpath='{.data.admin-password}' | base64 -d && echo
```

Основные метрики GPU, которые мы смотрим:

- `DCGM_FI_DEV_GPU_UTIL` — утилизация GPU, в процентах
- `DCGM_FI_DEV_MEM_COPY_UTIL` — утилизация копирования памяти, в процентах
- `DCGM_FI_DEV_FB_USED` — занятая видеопамять (framebuffer), в MiB
- `DCGM_FI_DEV_POWER_USAGE` — энергопотребление, в ваттах
- `DCGM_FI_DEV_GPU_TEMP` — температура

Дашборд для графиков взяли готовый из каталога - NVIDIA DCGM dashboard, id 12239.

Результат проверки:

```
grafana admin password:
$ kubectl get secret -n monitoring monitoring-grafana \
    -o jsonpath='{.data.admin-password}' | base64 -d
<пароль-сгенерирован-helm-chart-ом>
```

Дальше надо убедиться, что Prometheus действительно ходит за метриками к DCGM, а не показывает пустоту.

```bash
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090 &
sleep 3
```

```
$ curl -s 'http://localhost:9090/api/v1/targets?state=active' | jq ...
pool=serviceMonitor/gpu-operator/nvidia-dcgm-exporter/0  health=up

$ curl -s 'http://localhost:9090/api/v1/query?query=DCGM_FI_DEV_GPU_UTIL'
{"status":"success", value: "0"}

Доступные DCGM-метрики: DCGM_FI_DEV_GPU_UTIL, DCGM_FI_DEV_FB_USED,
DCGM_FI_DEV_POWER_USAGE, DCGM_FI_DEV_GPU_TEMP, DCGM_FI_DEV_MEM_COPY_UTIL, ...
```

Prometheus и Grafana развёрнуты, DCGM в состоянии up, метрики GPU доступны.

---

## Этап 11. Эксперимент 1: Exclusive GPU

В первом эксперименте карта целиком отдаётся одной задаче. Сначала возвращаем device plugin в дефолтный режим без разделения:

```bash
NODE="$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')"
kubectl label node "$NODE" nvidia.com/device-plugin.config- || true
kubectl rollout restart -n gpu-operator daemonset/nvidia-device-plugin-daemonset

kubectl describe node "$NODE" | sed -n '/Capacity:/,/Allocatable:/p'
# nvidia.com/gpu: 1
```

Теперь запускаем бенчмарк. Это одна тяжёлая задача, которая просит nvidia.com/gpu: 1 и считает перемножение матриц 8192 на 8192, 200 шагов:

```bash
kubectl delete job -n gpu-lab --ignore-not-found torch-benchmark
kubectl apply -f gpu-lab/torch-benchmark-exclusive.yaml
kubectl logs -n gpu-lab -f job/torch-benchmark
```

Состояние узла в режиме exclusive:

```
Capacity:
  nvidia.com/gpu:  1
Allocatable:
  nvidia.com/gpu:  1
```

Метки nvidia.com/device-plugin.config на узле нет, значит берётся ключ default из ConfigMap device-plugin-config. Это режим без разделения: одна карта целиком на один под.

Результат бенчмарка:

```text
torch_version  : 2.5.1+cu124
cuda_available : True
gpu_name       : Tesla T4
gpu_memory_gb  : 14.56
cuda_runtime   : 12.4
matrix_size    : 8192x8192
steps          : 200 (warmup 10)
------------------------------------------------------------
avg_step_sec    : 0.261517
min_step_sec    : 0.254462
max_step_sec    : 0.266537
total_sec       : 52.304
throughput_tflops: 4.20
peak_cuda_mem_gb : 1.008
============================================================
RESULT_JSON {'mode': 'exclusive', 'gpu_name': 'Tesla T4', 'gpu_memory_gb': 14.56,
 'matrix_size': 8192, 'steps': 200, 'avg_step_sec': 0.261517, 'min_step_sec': 0.254462,
 'max_step_sec': 0.266537, 'peak_cuda_mem_gb': 1.008, 'throughput_tflops': 4.20}
```

Метрики GPU из Prometheus и DCGM за время прогона. Интервал скрейпа 5 секунд, значения пиковые по окну активной нагрузки:

| Метрика (DCGM)             | Пик во время нагрузки| Комментарий                         |
|----------------------------|----------------------|-------------------------------------|
| `DCGM_FI_DEV_GPU_UTIL`     | 100%                 | загрузка SM держится на 100%        |
| `DCGM_FI_DEV_FB_USED`      | 1160 MiB             | около 1.13 GiB из 14.56 GiB (8%)    |
| `DCGM_FI_DEV_POWER_USAGE`  | 69.74 W              | при TDP T4 70 W карта на пределе    |
| `DCGM_FI_DEV_GPU_TEMP`     | 52 (старт 34)        | прогрев под постоянной нагрузкой    |
| `DCGM_FI_DEV_MEM_COPY_UTIL`| 26%                  | копирование между памятью и ядром невелико |

Если смотреть на цифры по времени (каждые 5 секунд), то загрузка идёт по цепочке 0, 0, 100, 100 и так далее до 100, мощность растёт с 14.3 до 69.2 и затем до 69.7 W, занятая память поднимается с 0 до 1160 MiB, температура с 34 до 43 и до 52. Первые примерно 10 секунд уходят на выделение тензоров и прогрев, дальше карта выходит на 100% до конца прогона. GPU занята полностью, но по памяти почти пуста (8%), то есть запас по VRAM простаивает.

Скриншоты Grafana для режима exclusive:

Часть 1 — температура, мощность, частоты SM:

![Grafana — exclusive (temp / power / SM clocks)](screenshots/exclusive_grafana_pt1.jpg)

Часть 2 — утилизация, Tensor Core, framebuffer:

![Grafana — exclusive (util / tensor / framebuffer)](screenshots/exclusive_grafana_pt2.jpg)

На графиках видно, что загрузка GPU выходит на 100%, мощность держится около 70 Вт, температура растёт до 66 градусов, частота SM около 765 МГц, занятая видеопамять около 1.16 GiB (то есть карта по памяти почти пуста), а утилизация Tensor Core равна 0%.

---

## Этап 12. Эксперимент 2: Time-slicing

Во втором эксперименте карту делим на 4 слота по времени. Включаем профиль `t4-timeslicing-4`:

```bash
NODE="$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')"
kubectl label node "$NODE" nvidia.com/device-plugin.config=t4-timeslicing-4 --overwrite
kubectl rollout restart -n gpu-operator daemonset/nvidia-device-plugin-daemonset

kubectl describe node "$NODE" | sed -n '/Capacity:/,/Allocatable:/p'
# nvidia.com/gpu.shared: 4
```

Запускаем сразу 4 параллельные задачи:

```bash
for i in 1 2 3 4; do
  kubectl delete job -n gpu-lab --ignore-not-found "torch-benchmark-ts-$i"
  sed "s/name: torch-benchmark/name: torch-benchmark-ts-$i/" \
    gpu-lab/torch-benchmark-shared.yaml | kubectl apply -f -
done

for i in 1 2 3 4; do
  echo "===== torch-benchmark-ts-$i ====="
  kubectl logs -n gpu-lab "job/torch-benchmark-ts-$i"
done
```

В ConfigMap device-plugin-config для профиля `t4-timeslicing-4` стоит renameByDefault: true, поэтому 4 нарезанные по времени реплики публикуются как ресурс nvidia.com/gpu.shared, а не nvidia.com/gpu. То есть задача явно просит именно общий ресурс, и сразу понятно, что она работает на поделённой карте.

Состояние узла после применения профиля:

```
Capacity:
  nvidia.com/gpu:         4
  nvidia.com/gpu.shared:  4
Allocatable:
  nvidia.com/gpu.shared:  4
Labels:
  nvidia.com/gpu.replicas=4
  nvidia.com/gpu.sharing-strategy=time-slicing
```

Запущены 4 параллельные задачи (torch-benchmark-ts-1..4), каждая просит nvidia.com/gpu.shared: 1. Все 4 одновременно перешли в Running:

```
torch-benchmark-ts-1-xf77r   1/1   Running
torch-benchmark-ts-2-86dgm   1/1   Running
torch-benchmark-ts-3-s4lsb   1/1   Running
torch-benchmark-ts-4-dkfjh   1/1   Running
```

Результаты бенчмарка на каждую задачу (matmul 8192, 200 шагов):

| Job | avg_step_sec | total_sec | TFLOPS | peak_cuda_mem_gb |
|-----|--------------|-----------|--------|------------------|
| ts-1 | 1.324207 | 264.842 | 0.83 | 1.008 |
| ts-2 | 1.324113 | 264.823 | 0.83 | 1.008 |
| ts-3 | 1.323513 | 264.703 | 0.83 | 1.008 |
| ts-4 | 1.324131 | 264.827 | 0.83 | 1.008 |

Разброс между задачами меньше 0.15 секунды, то есть time-slicing делит GPU честно, по очереди и равными квантами времени.

Если сравнить одну задачу с режимом exclusive:

- время шага выросло с 0.2615 до 1.324 секунды, то есть каждая задача стала примерно в 5.06 раза медленнее;
- TFLOPS на задачу упал с 4.20 до 0.83 (примерно в 5 раз, потому что рядом ещё 3 конкурента плюс накладные расходы);
- память на задачу не изменилась (1.008 GiB), но 4 копии живут одновременно, поэтому в видеопамяти суммарно занято 4634 MiB. Time-slicing память не делит, она общая.

Суммарная пропускная способность:

- exclusive: 1 задача за 52 секунды даёт 4.20 TFLOPS;
- time-slicing: 4 задачи за примерно 265 секунд дают 4 * 0.83 = 3.32 TFLOPS суммарно (примерно 21% теряется на переключение между задачами);
- если бы те же 4 задачи прогнать в exclusive по очереди, ушло бы 4 * 52 = 208 секунд. Таким образом, time-slicing оказался даже медленнее последовательного прогона из-за накладных расходов на переключения. Выгода time-slicing не в ускорении, а в плотности: много мелких или часто простаивающих задач помещаются на одну карту и стартуют все сразу.

Метрики GPU из Prometheus и DCGM за время прогона (окно нагрузки около 253 секунд, лог `logs/12-timeslicing-metrics.log`):

| Метрика (DCGM)            | Пик    | Среднее | Комментарий                                   |
|---------------------------|--------|---------|-----------------------------------------------|
| `DCGM_FI_DEV_GPU_UTIL`    | 100%  | 100%    | GPU не простаивает (4 задачи в очереди)        |
| `DCGM_FI_DEV_FB_USED`     | 4634 MiB | 4634 MiB | в 4 раза больше, чем в exclusive, память общая |
| `DCGM_FI_DEV_POWER_USAGE` | 72.63 W | 69.43 W | выше, чем в exclusive, карта всегда занята     |
| `DCGM_FI_DEV_GPU_TEMP`    | 66   | 58.7  | греется сильнее, дольше под нагрузкой          |
| `DCGM_FI_DEV_MEM_COPY_UTIL`| 58%  | 45.2%  | в 2 раза больше из-за переключения контекста   |

Главное наблюдение - в time-slicing средняя загрузка GPU равна 100%, но это занятость, а не полезная работа. Значительная часть уходит на смену контекстов между 4 задачами, отсюда и рост MEM_COPY_UTIL, и падение TFLOPS на задачу.

Скриншоты Grafana для режима time-slicing (4 задачи):

Температура, мощность, частоты SM:

![Grafana — time-slicing (temp / power / SM clocks)](screenshots/timeslicing_pt1.jpg)

Утилизация, Tensor Core, framebuffer:

![Grafana — time-slicing (util / tensor / framebuffer)](screenshots/timeslicing_pt2.jpg)

Отличие от exclusive хорошо видно на двух панелях. Суммарная мощность GPU около 746 Вт против 596 Вт у одной задачи, потому что на карте сразу 4 активных контекста. Занятая видеопамять около 4.63 GiB в максимуме, 4 х 1.16 GiB, то есть память выросла ровно в 4 раза. Загрузка GPU при этом так же держится на 100%.

---

## Этап 13. Эксперимент 3: MPS (CUDA Multi-Process Service)

В третьем эксперименте те же 4 задачи запускаются на ресурсе nvidia.com/gpu.shared, но уже через общий MPS-сервер. В отличие от time-slicing, здесь задачи работают на карте по-настоящему одновременно, а каждой выделена своя квота вычислительных блоков.

```bash
NODE="$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')"
kubectl label node "$NODE" nvidia.com/device-plugin.config=t4-mps-4 --overwrite
kubectl rollout restart -n gpu-operator daemonset/nvidia-device-plugin-daemonset

# подождать >=60 c, дать MPS-демону подняться
sleep 60
kubectl get node "$NODE" -o jsonpath='{"alloc shared="}{.status.allocatable.nvidia\.com/gpu\.shared}{"\n"}'
# alloc shared=4
```

Профиль `t4-mps-4` в ConfigMap device-plugin-config настроен так: migStrategy: none, секция sharing.mps с renameByDefault: true и replicas: 4 на nvidia.com/gpu. Реплики, как и в time-slicing, публикуются как nvidia.com/gpu.shared.

Device-plugin рано проверяет MPS-демон, а демон поднимается чуть позже. Чтобы не поймать эту гонку, надёжнее сначала дождаться готовности control-daemon, и только потом перезапускать device-plugin:

```bash
kubectl rollout status ds/nvidia-device-plugin-mps-control-daemon -n gpu-operator --timeout=120s
kubectl rollout restart ds/nvidia-device-plugin-daemonset -n gpu-operator
```

Однако, можно просто подождать около 60 секунд: система приходит в порядок сама.

### 13.2. MPS поднялся

```text
# состояние ноды в MPS-режиме
sharing-strategy: mps
mps.capable:      true
capacity:    gpu=0  shared=4
allocatable: gpu=0  shared=4
mps-control-daemon DS: DESIRED=1 READY=1
```

Тут видна разница с time-slicing. Там capacity nvidia.com/gpu оставался равен 4, а при MPS физический nvidia.com/gpu обнуляется (gpu=0), и вся ёмкость выражена через nvidia.com/gpu.shared=4. То есть карта целиком отдана под MPS-сервер.

Запускаем 4 параллельные задачи (каждая просит nvidia.com/gpu.shared: 1), все 4 сразу переходят в Running, потом в Complete:

```text
torch-benchmark-mps-1   Complete   1/1
torch-benchmark-mps-2   Complete   1/1
torch-benchmark-mps-3   Complete   1/1
torch-benchmark-mps-4   Complete   1/1
```

### 13.3. Результаты бенчмарка (на каждый job, matmul 8192, 200 шагов)

| Job | avg_step_sec | total_sec | TFLOPS | peak_cuda_mem_gb |
|-----|--------------|-----------|--------|------------------|
| mps-1 | 1.742048 | 348.410 | 0.63 | 1.008 |
| mps-2 | 1.742047 | 348.410 | 0.63 | 1.008 |
| mps-3 | 1.742199 | 348.440 | 0.63 | 1.008 |
| mps-4 | 1.742080 | 348.417 | 0.63 | 1.008 |

Разброс между задачами меньше 0.0002 секунды. MPS делит ресурс даже ровнее, чем time-slicing (< 0.15 секунды), потому что все процессы идут параллельно через общий MPS-сервер с заданным лимитом 25% SM на каждый.

Метрики GPU из Prometheus и DCGM (окно нагрузки около 346 секунд, лог `logs/13-mps-metrics.log`):

| Метрика (DCGM)            | Пик    | Среднее | Комментарий                                |
|---------------------------|--------|---------|--------------------------------------------|
| `DCGM_FI_DEV_GPU_UTIL`    | 100 %  | 100 %   | GPU постоянно занят                         |
| `DCGM_FI_DEV_FB_USED`     | 4422 MiB | 4422 MiB | 4 копии, но меньше, чем в time-slicing (4634) |
| `DCGM_FI_DEV_POWER_USAGE` | 70.39 W | 69.02 W | на уровне TDP                              |
| `DCGM_FI_DEV_GPU_TEMP`    | 67   | 60.0  | сопоставимо с time-slicing                  |
| `DCGM_FI_DEV_MEM_COPY_UTIL`| 82 %  | 45.5 %  | пик на старте, когда грузятся контексты в MPS |

### 13.4. MPS vs time-slicing

На этой нагрузке MPS дал 1.742 секунды на шаг (0.63 TFLOPS на задачу, 2.52 TFLOPS суммарно), а time-slicing дал 1.324 секунды на шаг (0.83 на задачу, 3.32 TFLOPS суммарно). То есть MPS здесь хуже, хотя в теории он эффективнее. Причины такие:

- Оператор настроил MPS с лимитом 25% SM на реплику (`set_default_active_thread_percentage 25`) и 3840 MiB памяти. Таким образом, каждая задача получает ровно четверть вычислительных блоков и не может занять больше.
- Бенчмарк это плотный matmul, который сам по себе грузит SM на 100%. Для такой нагрузки лимит в 25% SM работает как потолок, 4 задачи по 25% дают в сумме не больше одной полной карты, и из этого ещё вычитаются накладные расходы MPS-сервера на координацию. В итоге выходит даже ниже, чем у round-robin в time-slicing, где задача в свой квант времени использует все SM.
- MPS выигрывает там, где задачи разные и не загружают SM полностью, например инференс с маленькими батчами. Тогда параллельное исполнение нескольких ядер через MPS-сервер заполняет пустоты в утилизации, чего time-slicing не умеет, а на 4 одинаковых тяжёлых задачах этого преимущества нет.

Меньшая занятая память у MPS (4422 против 4634 MiB) объясняется общим MPS-сервером: один набор серверных CUDA-контекстов вместо 4 полностью независимых, как в time-slicing.

После прогона возвращаемся в режим exclusive.

Скриншоты Grafana для режима MPS (4 задачи):

Температура, мощность, частоты SM:

![Grafana — MPS (temp / power / SM clocks)](screenshots/mps_pt1.jpg)

Утилизация, Tensor Core, framebuffer:

![Grafana — MPS (util / tensor / framebuffer)](screenshots/mps_pt2.jpg)

Надёжное отличие MPS от time-slicing на этих графиках это более низкая частота SM, около 690 МГц против 765 у time-slicing. Это прямое следствие квоты active_thread_percentage 25 на реплику. Занятая видеопамять около 4.42 GiB (среднее равно максимуму, потому что общий MPS-сервер выделяет память сразу), суммарная мощность 758 Вт, загрузка GPU 100%, Tensor Core 0% (fp32-matmul). Все 4 процесса работают через общий MPS-контекст, в логе это видно как 4 строки `NEW CLIENT … Server already exists` (`13-mps-daemon.log`).

---

## Этап 14. Сравнение режимов и выводы

### Сводная таблица результатов

Бенчмарк во всех режимах одинаковый: matmul 8192 на 8192 в fp32, 200 шагов (плюс 10 на прогрев), на Tesla T4. Метрики GPU взяты из Prometheus и DCGM (скрейп раз в 5 секунд).

| Параметр | Exclusive (1 задача) | Time-slicing (4 задачи, `t4-timeslicing-4`) | MPS (4 задачи, `t4-mps-4`) |
|---|---|---|---|
| Параллельных задач на 1 GPU | 1 | 4 | 4 |
| Ресурс в k8s | `nvidia.com/gpu: 1` | `nvidia.com/gpu.shared: 4` | `nvidia.com/gpu.shared: 4` |
| Тип разделения | нет (вся карта) | по времени (round-robin) | по месту (квота SM) |
| avg_step_sec на задачу | 0.2615 c | 1.324 c (в 5.06 раза) | 1.742 c (в 6.66 раза) |
| TFLOPS на задачу | 4.20 | 0.83 | 0.63 |
| Суммарный TFLOPS | 4.20 | 4 на 0.83 = 3.32 | 4 на 0.63 = 2.52 |
| Время завершить 4 задачи | 4 на 52 = 208 c (по очереди) | 265 c (все сразу) | 348 c (все сразу) |
| peak_cuda_mem на задачу | 1.008 GiB | 1.008 GiB | 1.008 GiB |
| `FB_USED` суммарно (DCGM) | 1160 MiB | 4634 MiB (в 4 раза) | 4422 MiB (общий MPS-сервер) |
| `GPU_UTIL` среднее (DCGM) | 50% * | 100% | 100% |
| `GPU_UTIL` пик | 100% | 100% | 100% |
| `POWER` пик / сред (DCGM) | 69.7 / 42.5 W * | 72.6 / 69.4 W | 70.4 / 69.0 W |
| `GPU_TEMP` пик (DCGM) | 52  | 66  | 67  |
| `MEM_COPY_UTIL` пик (DCGM) | 26% | 58% | 82% (старт) |
| Изоляция по памяти | полная (вся карта) | нет (VRAM общий) | частичная (квота 3840 MiB на реплику) |
| Изоляция по вычислениям | полная | нет (кванты времени) | частичная (квота 25% SM на реплику) |

\*exclusive занижено окном измерения, потому что в окно попали примерно 10 секунд прогрева, когда GPU простаивает на выделении тензоров. В активной фазе у exclusive те же стабильные 100% загрузки и около 69 W.

Характеристики Tesla T4:

| Характеристика | Значение |
|---|---|
| CUDA-ядер (FP32) | 2560 |
| Базовая частота | 585 МГц |
| Boost-частота | 1590 МГц |
| Пик FP32 | 8.1 TFLOPS (= 2560 x 2 x 1590 МГц) |
| Память | 16 GB GDDR6, 320 GB/s |
| TDP | 70 Вт |

Пиковый FP32 в бенчмарках 4.20 TFLOPS из заявленных 8.1, то есть примерно 52%. Истинные 8.1 TFLOPS считаются на boost-частоте 1590 МГц, которую T4 физически не может держать под долгой FP32-нагрузкой из-за лимита TDP 70 Вт:

- мощность уперлась примерно в 70 Вт, а это ровно TDP, значит карта работает на потолке питания;
- частота SM при этом была на уровне 765 МГц, а не на 1590 МГц.

Утилизация Tensor Core во всех прогонах равна 0%, значит matmul шёл на обычных FP32 CUDA-ядрах, а не на TF32 или Tensor Cores.

- Time-slicing теряет около 21% на переключение контекста между 4 процессами. Это видно по росту MEM_COPY_UTIL с 26% до 58%: больше времени уходит на перекачку и смену состояния, а не на сам счёт.
- MPS теряет около 40%, и здесь ограничитель не накладные расходы, а квота 25% SM на реплику, заданная оператором.

### Ответы на вопросы

**Почему в exclusive одна задача обычно выполняется быстрее?**

Потому что она получает всю карту целиком и ни с кем её не делит. Все вычислительные блоки (SM) и вся видеопамять в её распоряжении, и нет накладных расходов на переключение между задачами. В результатах экспериментов это видно прямо: в exclusive шаг 0.2615 секунды и 4.20 TFLOPS, а та же задача в time-slicing замедляется до 1.324 секунды на шаг (0.83 TFLOPS), а в MPS до 1.742 секунды (0.63 TFLOPS). Бенчмарк это плотный matmul, который сам по себе загружает все SM на 100%, поэтому делить тут нечего, любое разделение только отнимает у задачи ресурсы и добавляет накладные расходы, а ускорить её не может.

**Почему в time-slicing можно запустить несколько pod на одной GPU?**

Потому что time-slicing меняет то, как карта показана Kubernetes. В обычном режиме нода отдаёт один ресурс nvidia.com/gpu: 1, и его может занять только один под. В профиле time-slicing device-plugin публикует ту же карту как 4 реплики ресурса nvidia.com/gpu.shared, и планировщик считает, что доступно 4 слота. Поэтому 4 пода с запросом nvidia.com/gpu.shared: 1 планируются на один физический GPU. На уровне железа карта всё равно одна, просто GPU быстро переключается между процессами по таймеру, равными квантами по кругу. В эксперименте все 4 пода ушли в Running одновременно. Важно понимать, что это разделение доступа, а не умножение мощности. Каждый под получает примерно четверть времени карты плюс платит за переключение контекста, поэтому замедление вышло не в 4, а примерно в 5 раз (видно по росту MEM_COPY_UTIL с 26% до 58% и по тому, что 4 задачи заняли 265 секунд вместо идеальных 208).

**Какие риски появляются при разделении одной GPU между несколькими pod?**

- Нет изоляции памяти (в time-slicing). Видеопамять общая, лимита на под нет. Если поды суммарно запросят больше 16 ГБ, лишний не перезапишет чужие данные, а упадёт с ошибкой out of memory. То есть жадный сосед может уронить остальных.
- Падение производительности на задачу. При плотной нагрузке шеринг не ускоряет, а замедляет каждую задачу (x5 в time-slicing и x6.66 в MPS).
- Взаимное влияние соседей. Тяжёлый под занимает карту, и остальные ждут или работают медленнее. Время выполнения становится непредсказуемым и зависит от соседей.
- Нет аппаратной защиты. Ни time-slicing, ни MPS не дают настоящей аппаратной изоляции. Поэтому шеринг T4 уместен среди доверенных задач, а не для разных пользователей с жёсткими гарантиями. Ошибка или зависание в одном процессе может задеть соседей по карте.

**Чем MPS концептуально отличается от обычного time-slicing?**

Это разные принципы деления одной карты.

- Time-slicing делит по времени. В каждый момент на GPU активна одна задача, остальные ждут свою очередь. Параллелизма на уровне вычислительных ядер нет, карта просто быстро переключается между процессами. Квот и изоляции нет совсем.
- MPS (Multi-Process Service) делит по месту. Несколько процессов исполняют свои ядра на карте одновременно через общий MPS-сервер, и каждому можно задать квоту по вычислениям и памяти.

**Какой режим вы бы выбрали для интерактивного JupyterLab, а какой для batch-задачи?**

Для интерактивного JupyterLab шеринг, лучше всего MPS, а если его нет, то time-slicing. Ноутбук почти всё время простаивает: пользователь думает, пишет код, смотрит результат, и карта между запусками ячеек стоит без дела. Сами запуски ячеек обычно короткие и не загружают карту целиком. Шеринг позволяет посадить несколько таких ноутбуков на одну карту и не держать целую GPU занятой ради одного юзера. MPS тут предпочтительнее потому, что нагрузка лёгкая и неполная: MPS умеет исполнять ядра разных ноутбуков на карте реально одновременно и заполнять простои, тогда как time-slicing просто переключается между ними по очереди. У MPS к тому же есть мягкая квота памяти на реплику (3840 MiB, видно в логе MPS-демона), то есть по памяти он защищён даже лучше, чем time-slicing, где лимита нет вовсе. Но это всё равно не аппаратная изоляция, как у MIG: квота мягкая, полной гарантии нет. Поэтому такой шеринг годится для доверенных пользователей, а не для случая, где произвольный сосед может занять всю память и уронить остальных.

Для batch-задачи exclusive. Это разовый расчёт, который надо посчитать быстро и предсказуемо, обычно он грузит карту целиком. Здесь важна максимальная скорость и отсутствие влияния соседей, а это ровно то, что даёт целая карта (4.20 TFLOPS против 0.83 и 0.63 при шеринге). Очередь из таких задач удобно прогонять по одной через планировщик, например через Slurm с запросом gpu:1, каждая задача получает всю карту, а планировщик ставит остальные в очередь, и при единственном GPU вторая задача ждёт, пока освободится первая.

### Итоговый вывод

- Для одной тяжёлой задачи берём exclusive. Максимальная скорость, нет накладных расходов.
- Для множества мелких или простаивающих задач берём time-slicing или MPS. Оба повышают утилизацию и плотность, но не ускоряют вычисления. Time-slicing проще и без квот, а MPS даёт настраиваемую изоляцию по вычислениям и памяти и параллелизм ядер, и лучше работает на разнородных нагрузках. На наших одинаковых плотных задачах time-slicing оказался быстрее из-за квоты MPS в 25% SM.
- Если нужна аппаратная изоляция для multi-tenant, нужна карта с MIG. T4 такого не умеет: ни time-slicing, ни MPS не дают полной аппаратной изоляции памяти.

---

## Этап 15. Диагностика и финальные артефакты

Все команды выполняются на control-plane ноде с `export KUBECONFIG=$HOME/.kube/config`.

### 15.1. Состояние нод (`kubectl get nodes -o wide`)

```bash
kubectl get nodes -o wide
```

```
NAME                   STATUS   ROLES           AGE   VERSION   INTERNAL-IP   EXTERNAL-IP   OS-IMAGE             KERNEL-VERSION       CONTAINER-RUNTIME
epd7knd5943oeke7n9i9   Ready    control-plane   42m   v1.34.8   10.129.0.20   <none>        Ubuntu 22.04.5 LTS   5.15.0-157-generic   containerd://2.2.1
```

Единственная нода в статусе Ready, роль control-plane (это single-node кластер, taint снят на этапе 5), Kubernetes v1.34.8, среда исполнения containerd 2.2.1.

### 15.2. Все поды кластера (`kubectl get pods -A`)

```bash
kubectl get pods -A -o wide
```

```
NAMESPACE      NAME                                                          READY   STATUS      RESTARTS      AGE     NODE
gpu-lab        torch-benchmark-ncznj                                         0/1     Completed   0             17m     epd7knd5943oeke7n9i9
gpu-operator   gpu-feature-discovery-rxhwc                                   2/2     Running     0             40m     epd7knd5943oeke7n9i9
gpu-operator   gpu-operator-7569f8b499-vmvsg                                 1/1     Running     2 (32m ago)   41m     epd7knd5943oeke7n9i9
gpu-operator   gpu-operator-node-feature-discovery-gc-55ffc49ccc-jvsn4       1/1     Running     0             41m     epd7knd5943oeke7n9i9
gpu-operator   gpu-operator-node-feature-discovery-master-6b5787f695-2qp47   1/1     Running     2 (32m ago)   41m     epd7knd5943oeke7n9i9
gpu-operator   gpu-operator-node-feature-discovery-worker-tnpsv              1/1     Running     0             41m     epd7knd5943oeke7n9i9
gpu-operator   nvidia-container-toolkit-daemonset-xfjx7                      1/1     Running     0             40m     epd7knd5943oeke7n9i9
gpu-operator   nvidia-cuda-validator-6kpq2                                   0/1     Completed   0             36m     epd7knd5943oeke7n9i9
gpu-operator   nvidia-dcgm-exporter-shpwm                                    1/1     Running     0             40m     epd7knd5943oeke7n9i9
gpu-operator   nvidia-device-plugin-daemonset-q4hwt                          2/2     Running     0             4m27s   epd7knd5943oeke7n9i9
gpu-operator   nvidia-driver-daemonset-pzwbj                                 1/1     Running     0             40m     epd7knd5943oeke7n9i9
gpu-operator   nvidia-operator-validator-w944h                               1/1     Running     0             40m     epd7knd5943oeke7n9i9
kube-flannel   kube-flannel-ds-mkhlq                                         1/1     Running     0             42m     epd7knd5943oeke7n9i9
kube-system    coredns-66bc5c9577-4zr65                                      1/1     Running     0             42m     epd7knd5943oeke7n9i9
kube-system    coredns-66bc5c9577-c2587                                      1/1     Running     0             42m     epd7knd5943oeke7n9i9
kube-system    etcd-epd7knd5943oeke7n9i9                                     1/1     Running     1             42m     epd7knd5943oeke7n9i9
kube-system    kube-apiserver-epd7knd5943oeke7n9i9                           1/1     Running     1             42m     epd7knd5943oeke7n9i9
kube-system    kube-controller-manager-epd7knd5943oeke7n9i9                  1/1     Running     6 (32m ago)   42m     epd7knd5943oeke7n9i9
kube-system    kube-proxy-n9574                                              1/1     Running     0             42m     epd7knd5943oeke7n9i9
kube-system    kube-scheduler-epd7knd5943oeke7n9i9                           1/1     Running     6 (32m ago)   42m     epd7knd5943oeke7n9i9
monitoring     alertmanager-monitoring-kube-prometheus-alertmanager-0        2/2     Running     0             30m     epd7knd5943oeke7n9i9
monitoring     monitoring-grafana-69c59b5787-f6bjx                           3/3     Running     0             30m     epd7knd5943oeke7n9i9
monitoring     monitoring-kube-prometheus-operator-68549fbb87-kh69t          1/1     Running     0             30m     epd7knd5943oeke7n9i9
monitoring     monitoring-kube-state-metrics-7f7f8474d9-h4zgs                1/1     Running     0             30m     epd7knd5943oeke7n9i9
monitoring     monitoring-prometheus-node-exporter-gqpsj                     1/1     Running     0             30m     epd7knd5943oeke7n9i9
monitoring     prometheus-monitoring-kube-prometheus-prometheus-0            2/2     Running     0             30m     epd7knd5943oeke7n9i9
```

Все системные поды и поды GPU Operator и мониторинга в статусе Running или Completed. torch-benchmark и nvidia-cuda-validator в статусе Completed это уже отработавшие задача и валидатор.

### 15.3. `nvidia-smi` из пода

Запускаем разовый под с лимитом nvidia.com/gpu: 1:

```bash
kubectl run smi-check -n gpu-lab --restart=Never \
  --image=nvcr.io/nvidia/cuda:12.4.1-base-ubuntu22.04 \
  --limits=nvidia.com/gpu=1 -- nvidia-smi
kubectl wait --for=condition=Ready pod/smi-check -n gpu-lab --timeout=90s
kubectl logs smi-check -n gpu-lab
kubectl delete pod smi-check -n gpu-lab
```

```
Fri May 29 07:30:18 2026
+-----------------------------------------------------------------------------------------+
| NVIDIA-SMI 580.105.08             Driver Version: 580.105.08     CUDA Version: 13.0     |
+-----------------------------------------+------------------------+----------------------+
| GPU  Name                 Persistence-M | Bus-Id          Disp.A | Volatile Uncorr. ECC |
| Fan  Temp   Perf          Pwr:Usage/Cap |           Memory-Usage | GPU-Util  Compute M. |
|                                         |                        |               MIG M. |
|=========================================+========================+======================|
|   0  Tesla T4                       On  |   00000000:8B:00.0 Off |                    0 |
| N/A   30C    P8             14W /   70W |       0MiB /  15360MiB |      0%      Default |
|                                         |                        |                  N/A |
+-----------------------------------------+------------------------+----------------------+

+-----------------------------------------------------------------------------------------+
| Processes:                                                                              |
|  GPU   GI   CI              PID   Type   Process name                        GPU Memory |
|        ID   ID                                                               Usage      |
|=========================================================================================|
|  No running processes found                                                             |
+-----------------------------------------------------------------------------------------+
```

Под видит физическую Tesla T4 целиком (15360 MiB, лимит мощности 70 W), драйвер 580.105.08, CUDA 13.0. Поле MIG M.: N/A означает, что MIG на T4 не поддерживается.

### 15.4. Диагностический чек-лист

Краткий набор команд для быстрой проверки, что всё работает. Удобно прогонять при повторном развёртывании:

```bash
# Нода Ready и среда исполнения
kubectl get nodes -o wide

# Аппаратные ресурсы GPU видны планировщику
kubectl get node -o jsonpath='{range .items[*]}{.metadata.name}{"  gpu="}{.status.allocatable.nvidia\.com/gpu}{"  shared="}{.status.allocatable.nvidia\.com/gpu\.shared}{"\n"}{end}'
# Ожидаемо в exclusive: gpu=1  shared=

# Метки GPU (продукт, семейство, режим шеринга, MIG/MPS capable)
kubectl get node -o jsonpath='{.items[0].metadata.labels}' | tr ',' '\n' | grep -i 'nvidia\|gpu' | sort

# Стек GPU Operator поднят
kubectl get pods -n gpu-operator

# Валидатор отработал без ошибок
kubectl logs -n gpu-operator -l app=nvidia-operator-validator --tail=20

# DCGM exporter отдаёт метрики
kubectl get pods -n gpu-operator -l app=nvidia-dcgm-exporter
kubectl get servicemonitor -n gpu-operator

# Prometheus видит таргет dcgm (через port-forward 9090)
#   kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090 &
#   curl -s 'http://localhost:9090/api/v1/query?query=DCGM_FI_DEV_GPU_UTIL' | python3 -m json.tool

# Контейнерный nvidia-smi
kubectl run smi-check -n gpu-lab --restart=Never \
  --image=nvcr.io/nvidia/cuda:12.4.1-base-ubuntu22.04 \
  --limits=nvidia.com/gpu=1 -- nvidia-smi && \
  kubectl wait --for=condition=Ready pod/smi-check -n gpu-lab --timeout=90s && \
  kubectl logs smi-check -n gpu-lab; kubectl delete pod smi-check -n gpu-lab
```

Ключевые ожидаемые значения меток ноды в исходном (exclusive) состоянии:

```
nvidia.com/gpu.product        = Tesla-T4
nvidia.com/gpu.family         = turing
nvidia.com/gpu.compute.major  = 7      (compute capability 7.5)
nvidia.com/gpu.memory         = 15360
nvidia.com/gpu.count          = 1
nvidia.com/gpu.replicas       = 1
nvidia.com/gpu.sharing-strategy = none
nvidia.com/mig.capable        = false
nvidia.com/mps.capable        = false
nvidia.com/cuda.driver-version.full = 580.105.08
nvidia.com/cuda.runtime-version.full = 13.0
```

### 15.5. Версии компонентов

| Компонент | Версия | Как узнать |
|---|---|---|
| ОС | Ubuntu 22.04.5 LTS (kernel 5.15.0-157) | `kubectl get nodes -o wide` |
| Kubernetes | v1.34.8 | `kubectl get nodes -o wide` |
| Container runtime | containerd 2.2.1 | `kubectl get nodes -o wide` |
| CNI | Flannel (`kube-flannel-ds`) | `kubectl get pods -n kube-flannel` |
| GPU Operator | chart `gpu-operator-v25.10.1`, app v25.10.1 | `helm list -n gpu-operator` |
| NVIDIA driver | 580.105.08 | метка `nvidia.com/cuda.driver-version.full` / `nvidia-smi` |
| CUDA (нода) | 13.0 | метка `nvidia.com/cuda.runtime-version.full` |
| CUDA (образ бенчмарка) | 12.4.1 | образ `nvcr.io/nvidia/cuda:12.4.1-...` |
| kube-prometheus-stack | chart 86.0.1, app v0.91.0 | `helm list -n monitoring` |
| GPU | NVIDIA Tesla T4 (Turing, CC 7.5, 16 GB) | метки `nvidia.com/gpu.*` |

### 15.6. Возврат в исходное состояние

После экспериментов 2 и 3 (time-slicing и MPS) кластер возвращается в режим exclusive. Для этого снимаем с ноды метку профиля шеринга и перезапускаем device-plugin, чтобы он перечитал конфигурацию по умолчанию (профиль default):

```bash
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')

# Снять метку выбора профиля device-plugin (хвостовой "-" удаляет метку)
kubectl label node "$NODE" nvidia.com/device-plugin.config-

# Перезапустить device-plugin, чтобы применился профиль default
kubectl rollout restart daemonset/nvidia-device-plugin-daemonset -n gpu-operator
kubectl rollout status  daemonset/nvidia-device-plugin-daemonset -n gpu-operator --timeout=120s

# Убедиться, что нода снова отдаёт ровно 1 эксклюзивный GPU
kubectl get node -o jsonpath='{range .items[*]}{.metadata.name}{"  gpu="}{.status.allocatable.nvidia\.com/gpu}{"  shared="}{.status.allocatable.nvidia\.com/gpu\.shared}{"\n"}{end}'
# Ожидаемо: gpu=1  shared=
```

Проверка после отката (фактический результат на стенде):

```
allocatable: nvidia.com/gpu=1   nvidia.com/gpu.shared=0
nvidia.com/gpu.sharing-strategy = none
nvidia.com/gpu.replicas         = 1
```

---

## Итог

Лабораторная работа выполнена полностью. С нуля развёрнут одноузловой кластер Kubernetes v1.34 на VM с NVIDIA Tesla T4, установлен NVIDIA GPU Operator (драйвер 580.105.08, CUDA 13.0), поднят мониторинг (Prometheus, Grafana и DCGM exporter).

Проведены три эксперимента по совместному использованию GPU:

- Exclusive: 0.2615 секунды на шаг, около 4.20 TFLOPS на matmul 8192 в fp32, занятая память 1160 MiB.
- Time-slicing (4 реплики): 1.324 секунды на шаг (в 5.06 раза медленнее exclusive), суммарно 4634 MiB видеопамяти, средняя утилизация 100%. Растёт плотность, но без ускорения и без изоляции памяти.
- MPS (4 реплики): 1.742 секунды на шаг (в 6.66 раза медленнее exclusive), суммарно 4422 MiB видеопамяти, квота 25% SM и 3840 MiB на реплику. На этой плотной нагрузке MPS оказался медленнее time-slicing именно из-за жёсткой квоты SM.

---

## Источники (характеристики Tesla T4)

- [NVIDIA T4 Tensor Core GPU — официальная страница](https://www.nvidia.com/en-us/data-center/tesla-t4/)
- [NVIDIA T4 Datasheet (официальный PDF)](https://www.nvidia.com/content/dam/en-zz/Solutions/Data-Center/tesla-t4/t4-tensor-core-datasheet.pdf): 2560 CUDA-ядер, 8.1 TFLOPS FP32, 65 TFLOPS FP16, 16 GB GDDR6 320 GB/s, 70 Вт TDP
- [Tesla T4, спецификации TechPowerUp и CpuTronic](https://cputronic.com/en/gpu/nvidia-tesla-t4): база 585 МГц, boost 1590 МГц, FP32 = 8.141 TFLOPS
- [Microway, бенчмарки Turing Tesla T4](https://www.microway.com/hpc-tech-tips/nvidia-turing-tesla-t4-hpc-performance-benchmarks/)

Формула пика FP32: 2560 ядер на 2 FLOP за FMA на частоту. На boost 1590 МГц это 8.14 TFLOPS. На реально удерживаемой под нагрузкой частоте около 765 МГц (по DCGM) это около 3.9 TFLOPS, что согласуется с нашими 4.20 TFLOPS.

---

## Приложение A. Dynamic Resource Allocation (DRA)

Это сделано на этом же кластере. GPU выделен поду через DRA API (`resource.k8s.io/v1`, GA в Kubernetes 1.34) вместо классического device-plugin. После демонстрации DRA-драйвер удалён, а device-plugin возвращён. Кластер снова в исходном exclusive-состоянии (`gpu=1 shared=0 strategy=none`).

Полный лог: [`k8s-gpu-lab/logs/16-dra.log`](k8s-gpu-lab/logs/16-dra.log). Манифест демо: [`k8s-gpu-lab/gpu-lab/dra-gpu-demo.yaml`](k8s-gpu-lab/gpu-lab/dra-gpu-demo.yaml).

### A.1. Что такое DRA и зачем

Классический способ дать GPU поду, это счётный extended-resource `nvidia.com/gpu: 1` через device-plugin. Такой ресурс непрозрачен, это просто число. Нет атрибутов, нет выбора конкретного устройства, нет structured-параметров.

DRA (Dynamic Resource Allocation), это модель запроса устройств для Kubernetes. Она стала GA в 1.34 (группа `resource.k8s.io/v1`). Вместо счётчика вводятся объекты:

| Объект | Кто создаёт | Роль |
|---|---|---|
| DeviceClass | DRA-драйвер | класс устройств (напр. `gpu.nvidia.com`), то есть какие бывают GPU |
| ResourceSlice | kubelet-плагин драйвера | инвентарь: какие устройства физически есть на ноде и их атрибуты |
| ResourceClaim / ResourceClaimTemplate | пользователь | заявка: дай мне устройство из такого класса с такими свойствами |
| Allocation (в статусе claim) | планировщик | факт привязки конкретного устройства к claim |

**Чем это лучше device-plugin.** Устройства несут атрибуты (модель, объём памяти, compute capability) и capacity, по которым можно фильтровать (`selectors`). Claim проходит через обычный планировщик, а не через черный ящик kubelet. Поддерживаются шаринг claim между подами и сложные топологические запросы. Для NVIDIA DRA открывает дорогу к декларативному MIG/MPS на лету и multi-node NVLink (ComputeDomains).

### A.2. Предпосылки

```bash
# DRA API обслуживается как GA
kubectl api-resources | grep resource.k8s.io
# deviceclasses / resourceclaims / resourceclaimtemplates / resourceslices  resource.k8s.io/v1

# containerd собран с поддержкой CDI
sudo grep enable_cdi /etc/containerd/config.toml      # enable_cdi = true

# драйвер ставит GPU Operator в контейнере -> nvidiaDriverRoot=/run/nvidia/driver
ls /run/nvidia/driver
```

На single-node kubeadm-кластере control-plane-нода без taint (untainted), поэтому и controller, и kubelet-plugin DRA-драйвера планируются на неё без дополнительных tolerations.

### A.3. Переключение с device-plugin на DRA

За один и тот же T4 не должны бороться два потребителя. Поэтому сначала гасим device-plugin, и только потом ставим DRA-драйвер. Всё обратимо.

```bash
# бэкап values GPU Operator
helm get values gpu-operator -n gpu-operator -o yaml > /tmp/gpu-operator-values.backup.yaml

# Отключаем device-plugin
kubectl patch clusterpolicy cluster-policy --type merge \
  -p '{"spec":{"devicePlugin":{"enabled":false}}}'
# под nvidia-device-plugin-* исчезает; allocatable.nvidia.com/gpu -> 0
```

Лейбл `nvidia.com/gpu` остаётся в `capacity` ноды до перезапуска kubelet, но `allocatable` становится `0`. Этого достаточно: через device-plugin GPU больше не планируется, двойного захвата нет.

### A.4. Установка NVIDIA DRA driver

```bash
helm repo add nvidia https://helm.ngc.nvidia.com/nvidia/charts
helm repo update

helm install nvidia-dra-driver-gpu nvidia/nvidia-dra-driver-gpu \
  --version 25.12.0 \
  --namespace nvidia-dra-driver-gpu --create-namespace \
  --set nvidiaDriverRoot=/run/nvidia/driver \
  --set gpuResourcesEnabledOverride=true \
  --wait --timeout 5m
```

- `nvidiaDriverRoot=/run/nvidia/driver`: драйвер живёт в контейнере GPU Operator;
- `gpuResourcesEnabledOverride=true`: включает публикацию GPU-ресурсов (DeviceClass `gpu.nvidia.com` плюс соответствующий ResourceSlice).

Поднимаются два компонента:

```text
nvidia-dra-driver-gpu-controller-…        1/1 Running   # следит за claim'ами
nvidia-dra-driver-gpu-kubelet-plugin-…    2/2 Running   # инвентаризует GPU ноды, делает Prepare (CDI)
```

DeviceClass'ы создаются автоматически; нас интересует `gpu.nvidia.com`:

```bash
kubectl get deviceclasses
# gpu.nvidia.com, mig.nvidia.com, vfio.gpu.nvidia.com, compute-domain-*

kubectl get resourceslices
# epd…-gpu.nvidia.com-…   <node>   gpu.nvidia.com   <node>
```

ResourceSlice `gpu.nvidia.com` содержит ровно одно устройство `gpu-0` с атрибутами реального T4 (взято из `16-dra.log`):

```text
device: gpu-0
    productName            = Tesla T4
    architecture           = Turing
    cudaComputeCapability  = 7.5.0
    driverVersion          = 580.105.8
    cudaDriverVersion      = 13.0.0
    memory                 = 15Gi
```

То есть kubelet-плагин сам обнаружил карту и опубликовал её планировщику, причём с атрибутами, которых у `nvidia.com/gpu: 1` принципиально нет.

### A.5. Демонстрация: под получает GPU через ResourceClaim

Манифест ([`dra-gpu-demo.yaml`](k8s-gpu-lab/gpu-lab/dra-gpu-demo.yaml)) состоит из `ResourceClaimTemplate` и `Pod`, который ссылается на claim:

```yaml
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata: { name: single-gpu, namespace: gpu-lab }
spec:
  spec:
    devices:
      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.nvidia.com    # дай GPU из этого класса
            allocationMode: ExactCount
            count: 1
---
apiVersion: v1
kind: Pod
metadata: { name: dra-gpu-demo, namespace: gpu-lab }
spec:
  restartPolicy: Never
  resourceClaims:                              # Pod объявляет claim из шаблона
    - name: gpu
      resourceClaimTemplateName: single-gpu
  containers:
    - name: smi
      image: nvcr.io/nvidia/cuda:12.4.1-base-ubuntu22.04
      command: ["bash","-c","nvidia-smi; ls -l /dev/nvidia*"]
      resources:
        claims:                                # контейнер потребляет claim по имени
          - name: gpu
```

```bash
kubectl apply -f dra-gpu-demo.yaml
kubectl logs -n gpu-lab dra-gpu-demo
```

Под завершился `Succeeded`, внутри виден настоящий Tesla T4:

```text
=== DRA: GPU выделен через resource.k8s.io ===
CUDA_VISIBLE_DEVICES=
NVIDIA_VISIBLE_DEVICES=void
---
|   0  Tesla T4   On  | 00000000:8B:00.0 Off |  0 |
| N/A 29C P8  13W/70W |  0MiB/15360MiB |  0%  Default |
---
crw-rw-rw- 1 root root 195,   0 /dev/nvidia0       # ← узлы устройства проброшены через CDI
crw-rw-rw- 1 root root 236,   0 /dev/nvidia-uvm
crw-rw-rw- 1 root root 195, 255 /dev/nvidiactl
```

`NVIDIA_VISIBLE_DEVICES=void` это не ошибка. DRA-драйвер намеренно ставит переменную в `void`, чтобы legacy-логика `nvidia-container-runtime` не инжектила GPU по-старому через env. Вместо этого устройство пробрасывается через CDI. Отсюда и узлы `/dev/nvidia0`, `/dev/nvidia-uvm`, `/dev/nvidiactl` в контейнере. `nvidia-smi` видит карту, значит проброс рабочий.

### A.6. Аллокация: ResourceClaim в состоянии `allocated`

Если запустить долгоживущий под (`sleep 120`), claim видно живым:

```bash
kubectl get resourceclaim -n gpu-lab -o wide
# NAME                     STATE                AGE
# dra-gpu-hold-gpu-cd84f   allocated,reserved   6s
```

```text
claim: dra-gpu-hold-gpu-cd84f
  state allocated: True
  device: gpu-0  driver: gpu.nvidia.com  pool: <node>
  reservedFor: [(pods, dra-gpu-hold)]

# nvidia-smi -L из пода:
GPU 0: Tesla T4 (UUID: GPU-835f891a-b6e7-9755-306a-bb7d547d90df)
```

Лог kubelet-плагина показывает полный жизненный цикл DRA:

```text
nvlib.go:281            Adding device gpu-0 to allocatable devices
driver.go:423           About to announce device gpu-0
resourceslicecontroller "ResourceSlice informer has synced"
driver.go:370           Returning newly prepared devices for claim
                        'gpu-lab/dra-gpu-demo-…': [{[gpu] <node> gpu-0 …}]   # ← Prepare = CDI-инжекция
device_state.go:809     Unprepare: regular GPU: noop (GPU gpu-0-GPU-835f891a-…)  # ← очистка после пода
```

### A.7. Откат с DRA обратно на device-plugin

```bash
# удалить демо
kubectl delete pod -n gpu-lab dra-gpu-demo dra-gpu-hold --ignore-not-found
kubectl delete resourceclaimtemplate -n gpu-lab single-gpu --ignore-not-found

# снести DRA-драйвер
helm uninstall nvidia-dra-driver-gpu -n nvidia-dra-driver-gpu
kubectl delete namespace nvidia-dra-driver-gpu
# CRD самого драйвера
kubectl delete crd computedomaincliques.resource.nvidia.com computedomains.resource.nvidia.com

# вернуть device-plugin
kubectl patch clusterpolicy cluster-policy --type merge \
  -p '{"spec":{"devicePlugin":{"enabled":true}}}'

# проверка: исходное состояние восстановлено
kubectl get node -o jsonpath='{"gpu="}{.items[0].status.allocatable.nvidia\.com/gpu}{" shared="}{.items[0].status.allocatable.nvidia\.com/gpu\.shared}{" strategy="}{.items[0].metadata.labels.nvidia\.com/gpu\.sharing-strategy}{"\n"}'
# gpu=1 shared=0 strategy=none
```

После отката `resourceslices` и `deviceclasses` пусты. В кластере остаются только исходные релизы `gpu-operator` и `monitoring`, а device-plugin снова отдаёт 1 эксклюзивный GPU.

### A.8. Выводы по DRA

- DRA на Kubernetes 1.34 и Tesla T4 работает из коробки. API уже GA, containerd с CDI, GPU Operator управляет драйвером. Достаточно поставить `nvidia-dra-driver-gpu` и отключить device-plugin.
- Полезная нагрузка получает тот же физический GPU, но через декларативную, атрибутированную модель. Claim проходит через планировщик, устройство несёт модель, память и CC, а проброс идёт по CDI, а не по legacy-env.
- На T4 доступен только целый GPU (`gpu.nvidia.com`). MIG карта не поддерживает (Turing), поэтому `mig.nvidia.com` остаётся пустым. На картах с MIG (A100/H100) DRA позволяет нарезать MIG-профили заявками без ручной переконфигурации device-plugin. В этом главная практическая ценность DRA.
- device-plugin и DRA-драйвер, это взаимоисключающие потребители одного GPU. Переключение между ними обратимо и безопасно. Это проверено: кластер вернулся в исходное состояние без потерь.

---

## Приложение B. Кластер на Slurm с GPU (GRES)

Сделано на той же VM. Развёрнут single-node Slurm (slurmctld + slurmd + munge), GPU объявлен как GRES (`gpu:1`), а задача `sbatch --gres=gpu:1` успешно посчитала matmul на Tesla T4. Kubernetes при этом не тронут, Slurm работает нативными демонами хоста, а GPU делится по одному потребителю за раз. После Slurm k8s-под снова берёт GPU без проблем.

Логи и артефакты:
- лог: [`k8s-gpu-lab/logs/17-slurm.log`](k8s-gpu-lab/logs/17-slurm.log);
- конфиги: [`slurm/slurm.conf`](k8s-gpu-lab/slurm/slurm.conf), [`slurm/gres.conf`](k8s-gpu-lab/slurm/gres.conf);
- задача: [`slurm/gpu-job.sbatch`](k8s-gpu-lab/slurm/gpu-job.sbatch), [`slurm/gpu_bench.py`](k8s-gpu-lab/slurm/gpu_bench.py).

### B.1. Драйвер NVIDIA контейнерный

Slurm запускает задачи как процессы хоста, а не в контейнере. Но на этой VM драйвер NVIDIA ставит GPU Operator внутри контейнера. Поэтому на хосте:

```bash
nvidia-smi            # command not found
ls /dev/nvidia*       # на старте — пусто
```

Хорошая новость в том, что драйвер всё же загружает модули в ядро хоста (`insmod`), и ядро видит карту:

```bash
lsmod | grep nvidia
# nvidia_uvm, nvidia_modeset, nvidia  (загружены)
cat /proc/driver/nvidia/version
# NVRM version: ... 580.105.08
ls /proc/driver/nvidia/gpus
# 0000:8b:00.0   <- хост-ядро видит T4
```

А userspace (бинарь `nvidia-smi` и `libnvidia-ml.so`) лежит в rootfs драйвер-контейнера под `/run/nvidia/driver`. Контейнерный `nvidia-smi` запускается с хоста, если подсунуть его библиотеки:

```bash
sudo LD_LIBRARY_PATH=/run/nvidia/driver/usr/lib/x86_64-linux-gnu \
     /run/nvidia/driver/usr/bin/nvidia-smi -L
# GPU 0: Tesla T4 (UUID: GPU-835f891a-…)
```

Device-ноды `/dev/nvidia0`, `/dev/nvidiactl`, `/dev/nvidia-uvm` присутствуют на общей хостовой `devtmpfs`, их создаёт toolkit/kubelet. GPU доступен хост-процессам, нужно только объявить его Slurm-у как GRES и подцепить userspace драйвера во время задачи через `LD_LIBRARY_PATH`-враппер.

Выбранная стратегия это нативный Slurm плюс враппер. Ничего системного не ломаем, k8s и GPU Operator не трогаем, файлы драйвера только читаем.

### B.2. Установка Slurm + munge

```bash
sudo apt-get update
sudo apt-get install -y slurmctld slurmd slurm-client munge   # Slurm 21.08.5

# munge (служба аутентификации Slurm) ключ + запуск
sudo systemctl enable --now munge
munge -n | unmunge | grep STATUS        # STATUS: Success (0)

# точное железо ноды в синтаксисе slurm.conf:
sudo slurmd -C
# NodeName=… CPUs=8 SocketsPerBoard=1 CoresPerSocket=4 ThreadsPerCore=2 RealMemory=32091

sudo mkdir -p /var/spool/slurmctld /var/spool/slurmd /var/log/slurm
sudo chown slurm:slurm /var/spool/slurmctld /var/log/slurm
```

### B.3. Конфигурация

`/etc/slurm/slurm.conf`. Ключевое здесь `GresTypes=gpu`, `SelectType=select/cons_tres`, `Gres=gpu:1` на ноде. Полный файл лежит в [`slurm/slurm.conf`](k8s-gpu-lab/slurm/slurm.conf):

```ini
ClusterName=gpu-lab-slurm
SlurmctldHost=epd7knd5943oeke7n9i9
AuthType=auth/munge
SelectType=select/cons_tres          # учёт потребляемых ресурсов (нужно для GRES)
GresTypes=gpu                        # объявляем тип ресурса gpu
SlurmctldPort=6817                   # не конфликтует с k8s
SlurmdPort=6818
NodeName=epd7knd5943oeke7n9i9 CPUs=8 SocketsPerBoard=1 CoresPerSocket=4 \
         ThreadsPerCore=2 RealMemory=30000 Gres=gpu:1 State=UNKNOWN
PartitionName=gpu Nodes=ALL Default=YES MaxTime=INFINITE State=UP
```

`/etc/slurm/gres.conf` привязывает GRES к физическому устройству ([`slurm/gres.conf`](k8s-gpu-lab/slurm/gres.conf)):

```ini
Name=gpu File=/dev/nvidia0
```

Запуск и проверка:

```bash
sudo systemctl restart slurmctld slurmd
sinfo
# PARTITION AVAIL TIMELIMIT NODES STATE NODELIST
# gpu*        up   infinite     1  idle  epd7knd5943oeke7n9i9

scontrol show node epd7knd5943oeke7n9i9 | grep -E "Gres=|State="
#    Gres=gpu:1
#    State=IDLE
```

### B.4. GRES привязывает GPU

Slurm при запросе `--gres=gpu:1` сам выставляет `CUDA_VISIBLE_DEVICES`:

```bash
# negative control — без --gres GPU не виден:
srun -N1 -p gpu             bash -c 'echo CVD=[$CUDA_VISIBLE_DEVICES]'   # CVD=[]
# positive — с --gres карта назначена:
srun -N1 -p gpu --gres=gpu:1 bash -c 'echo CVD=[$CUDA_VISIBLE_DEVICES]'  # CVD=[0]
```

И планирование как конечного ресурса: при единственном GPU вторая `--gres=gpu:1` задача ждёт освобождения:

```text
 JOBID PARTITION  NAME    STATE   NODELIST(REASON)
     8       gpu  wrap  PENDING        (Resources)     # ждёт GPU
     7       gpu  wrap  RUNNING epd7knd5943oeke7n9i9    # держит GPU
```

То есть Slurm не пробрасывает GPU всем подряд, а выдаёт его как ресурс. Ровно это и нужно от GRES.

### B.5. Боевая задача: `sbatch` с nvidia-smi и PyTorch

Скрипт [`slurm/gpu-job.sbatch`](k8s-gpu-lab/slurm/gpu-job.sbatch) просит `--gres=gpu:1`, подцепляет контейнерный драйвер через `LD_LIBRARY_PATH`, гоняет `nvidia-smi`, а matmul-бенчмарк запускает в уже закешированном containerd образе `pytorch/pytorch:2.5.1-cuda12.4` через `ctr run`. На хосте нет CUDA-питона, поэтому torch исполняется в контейнере, с проброшенными device-нодами и libs:

```bash
sbatch slurm/gpu-job.sbatch          # -> Submitted batch job 4
scontrol show job 4 | grep -E "JobState|TresPerNode"
#    JobState=RUNNING
#    TresPerNode=gres:gpu:1           # GPU выделен задаче
```

Вывод задачи (`slurm-4.out`):

```text
Slurm GPU job
CUDA_VISIBLE_DEVICES (set by Slurm GRES) : 0
### nvidia-smi ###
Tesla T4, 15360 MiB, 580.105.08, 29
### PyTorch matmul-бенчмарк ###
torch 2.5.1+cu124 cuda_available True
gpu Tesla T4 | CUDA_VISIBLE_DEVICES= 0
matrix=8192 steps=50 avg_step=0.252641s throughput=4.35 TFLOPS
peak_mem=1.008 GiB
SLURM_GPU_JOB_OK
job finished
```

Задача считала на T4: 4.35 TFLOPS на matmul 8192 fp32. Это совпадает с k8s-режимом exclusive (4.20 TFLOPS). Та же карта, та же нагрузка, близкая производительность. Небольшая разница в пределах джиттера частоты и прогрева.

### B.6. Сосуществование с Kubernetes

Slurm и k8s используют один физический T4, поэтому действует правило: один потребитель за раз. После Slurm-задач проверено, что k8s-стек невредим

```bash
kubectl get node -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}'   # 1
# свежий k8s-под снова берёт GPU:
kubectl run … --image=nvcr.io/nvidia/cuda:… --limits=nvidia.com/gpu=1 -- nvidia-smi -L
# GPU 0: Tesla T4 (UUID: GPU-835f891a-…)   -> Succeeded
```

Порты Slurm (6817/6818) не пересекаются с k8s, а демоны Slurm не зависят от kubelet. При желании оба планировщика могут стоять рядом, разделяя GPU по времени, а в проде на разных нодах.

### B.7. Выводы по Slurm

- GPU в Slurm настраивается через GRES: `GresTypes=gpu` и `Gres=gpu:1` в `slurm.conf`, плюс `Name=gpu File=/dev/nvidia0` в `gres.conf`. При `--gres=gpu:1` Slurm сам выставляет `CUDA_VISIBLE_DEVICES` и учитывает GPU как конечный ресурс, то есть вторая задача ждёт.
- Контейнерный драйвер NVIDIA не мешает нативному Slurm. Модули в ядре хоста, device-ноды на общей devtmpfs, userspace берётся из `/run/nvidia/driver` через `LD_LIBRARY_PATH`. CUDA-нагрузку удобно гонять в уже закешированном containerd-образе.
- Slurm и Kubernetes делят одну карту по принципу один потребитель за раз. Ни один из стеков от установки Slurm не пострадал.

### B.8. Финальное состояние

Поскольку Slurm и k8s делят один GPU, по завершении демо демоны Slurm остановлены и убраны из автозапуска. Так при оценке основной k8s-части карту гарантированно держит только Kubernetes. Конфиги и пакеты оставлены, поэтому кластер Slurm воспроизводится одной командой.

```bash
sudo systemctl stop slurmd slurmctld
sudo systemctl disable slurmd slurmctld     # munge можно оставить
# k8s после этого: gpu=1 shared=0 strategy=none

# воспроизвести Slurm заново
sudo systemctl enable --now slurmctld slurmd
sbatch slurm/gpu-job.sbatch
```

