# k8s-infra

Универсальный, независимый от облачного провайдера и количества серверов шаблон HA-кластера Kubernetes (**Debian + k3s + Cilium eBPF + CloudNativePG + HA ClickHouse + Traefik + cert-manager + Multi-Tenant Argo CD + VictoriaMetrics/Logs**).

Репозиторий разделён на **3 независимых слоя**, чтобы не было жёсткой привязки к Hetzner и можно было в любой момент переехать на OVH / Selectel / bare-metal или менять число нод без переписывания конфигурации:

```text
k8s-infra/
├── providers/                  # Слой 1 (сменный): только создание VM и генерация inventory.yml
│   ├── hetzner/                # OpenTofu (hcloud): for_each по именам, Placement Groups, Firewall, Private Net
│   └── baremetal/              # Пример ручного inventory.yml для любого хостера / bare-metal
├── ansible/                    # Слой 2 (100% provider-agnostic): настройка ОС, HA k3s, бутстрап Argo CD
│   ├── group_vars/all.example.yml
│   ├── roles/
│   │   ├── base/               # sysctl под Postgres/K8s, noatime, изолированный nftables guard, опц. Tailscale
│   │   ├── k3s/                # HA k3s (1/3/5 CP + любые пулы db/workers; flannel/kube-proxy отключены)
│   │   ├── cilium/             # Day-1 бутстрап Cilium eBPF CNI + Hubble (через k3s 127.0.0.1:6444 без SPOF)
│   │   └── argocd/             # установка Argo CD + KSOPS (SOPS age decryption) и root App-of-Apps
│   ├── site.yml                # первичная установка или добавление новых нод (--limit)
│   ├── remove-node.yml         # безопасный drain + защита от потери etcd/CNPG/local-path PVC + удаление ноды
│   └── upgrade-k3s.yml         # rolling-обновление k3s по 1 ноде без даунтайма (делегирует kubectl на другую CP-ноду)
└── platform/                   # Слой 3 (100% чистый K8s + Helm-чарты через Argo CD)
    ├── apps/                   # App-of-Apps (11 официальных Helm-чартов + конфиги)
    ├── priority-classes/       # общекластерные PriorityClasses (databases > critical > default > low)
    ├── argocd-config/          # локальные аккаунты (satont, lexot, ci), RBAC, Telegram notifications, SSH hosts
    ├── tenants/                # изолированные Namespace + AppProject + ResourceQuota (satont + lexot)
    ├── databases/              # общие HA БД: 3× CNPG Postgres + 3× PgDog + 2× ClickHouse + 3× Keeper
    ├── cert-manager-issuers/   # Let's Encrypt HTTP-01 ClusterIssuers (общие TLS Secret'ы для всех Traefik)
    └── examples/               # шаблоны CNPG Cluster и Traefik IngressRoute + TLS
```

---

## Сетевая схема (прямой трафик Tencent Cloud по 80/443)

Кластер рассчитан на работу **без облачного Load Balancer** (чтобы не зависеть от провайдера) — внешний трафик от **Tencent Cloud (EdgeOne / CDN)** идёт напрямую на порты **80/443** ingress-нод:

```text
Internet ──▶ Tencent Cloud EdgeOne / CDN
                    │  HTTP/HTTPS :80 / :443 (active-active origin group + health checks)
                    ▼
        ┌───────────────────────────────────────────────┐
        │ 3× Control Plane + Traefik (ingress=true)     │
        │ etcd quorum + Traefik DaemonSet (hostPort 80/443)
        │ + cert-manager (TLS в K8s Secrets)            │
        └───────────────────┬───────────────────────────┘
                            │ Private Network (10.0.2.0/24) или WireGuard
          ┌─────────────────┴─────────────────┐
          ▼                                   ▼
   2× Workers (apps)                3× DB nodes (NVMe)
   [role=workers]                   [role=db, taint dedicated=db:NoSchedule]
   PgDog DaemonSet + Argo CD +      3× CNPG Postgres (SYNC ANY 1, RPO=0)
   VictoriaMetrics/Logs/Grafana     + 2× ClickHouse + 3× ClickHouse Keeper
```

- **Traefik** крутится как `DaemonSet` **на нодах с `ingress: true`** (по умолчанию — `3× control_plane`: 3 стабильных origin IP для Tencent Cloud, которые не меняются при добавлении/удалении воркеров). При желании можно перенести на `workers`, просто переставив `ingress = true` в `tfvars`.
- **Нет проблемы `acme.json` на нескольких Traefik:** TLS-сертификаты выпускает `cert-manager` и кладёт в Kubernetes `Secret`, откуда их читают все реплики Traefik.
- **Опционально:** если когда-нибудь понадобится Hetzner Load Balancer (`LB11`), в `providers/hetzner/terraform.tfvars` достаточно включить `create_load_balancer = true`.
- **Если переезжаешь на хостера без Private Network:** в `inventory.yml` выставляешь `cilium_wireguard_encryption: true` — **Cilium** сам прозрачно шифрует весь меж-нодовый трафик через WireGuard (`51871/udp`).

---

## Необходимые инструменты и переменные окружения

### Локальные инструменты

Можно поставить через [mise](https://mise.jdx.dev/) (`mise install` подтянет версии из [`mise.toml`](mise.toml)) + `ansible` (`pipx install ansible-core` или пакет ОС):

- `tofu` (OpenTofu `>= 1.8`, только для `providers/hetzner`)
- `ansible` / `ansible-playbook` + коллекции (`make ansible-deps`)
- `kubectl`, `kustomize`
- `sops`, `age` (опционально, для шифрования секретов)
- `argocd` CLI (опционально, для смены паролей аккаунтов)

### Переменные окружения (`.env`)

Скопируй [`.env.example`](.env.example) в `.env` (он в `.gitignore` — **никогда не коммить в публичную репу!**):

```bash
cp .env.example .env
# заполни значения и экспортируй в текущую сессию:
set -a && source .env && set +a
```

| Переменная | Обязательна? | Назначение |
| --- | --- | --- |
| `HCLOUD_TOKEN` | Для Hetzner | Read & Write API-токен из Hetzner Cloud Console |
| `K3S_TOKEN` | **Да** | Общий секрет кластера k3s (`openssl rand -hex 32`) |
| `TF_HTTP_USERNAME` / `TF_HTTP_PASSWORD` | Если GitLab state | Логин и Project Access Token для GitLab Managed Terraform State |
| `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` | Если S3 state | Ключи S3-бакета под `terraform.tfstate` (Yandex / Hetzner / R2 / AWS) |
| `TF_VAR_state_encryption_passphrase` | Опционально | Пароль (`>= 16` символов) для client-side шифрования state в OpenTofu |
| `TAILSCALE_AUTHKEY` | Опционально | Auth key Tailscale (если `tailscale_enabled: true` в `all.yml`) |
| `ETCD_S3_ACCESS_KEY` / `ETCD_S3_SECRET_KEY` | Если `k3s_etcd_s3_enabled: true` | S3-ключи для авто-бэкапов embedded `etcd` в k3s |
| `SOPS_AGE_KEY_FILE` | Опционально | Путь к приватному `age`-ключу для сидирования `argocd/sops-age` (KSOPS в `argocd-repo-server`) |

> **Форк репозитория:** если форкаешь `k8s-infra` под свой GitHub/GitLab URL, обнови `repoURL` в `platform/apps/*.yaml` и `platform_git_repo_url` в `ansible/group_vars/all.yml`:
> ```bash
> sed -i 's|https://github.com/Satont/k8s-infra.git|https://github.com/<you>/k8s-infra.git|g' platform/apps/*.yaml
> ```

---

## Быстрый старт (Day-1)

### Вариант A: Разворачивание на Hetzner Cloud через OpenTofu

1. **Настрой remote state** (чтобы `terraform.tfstate` никогда не попал в публичный GitHub):
   ```bash
   cp providers/hetzner/backend.hcl.example providers/hetzner/backend.hcl
   ```
   Раскомментируй нужный блок `backend "http"` (GitLab) или `backend "s3"` в [`providers/hetzner/versions.tf`](providers/hetzner/versions.tf) и заполни `providers/hetzner/backend.hcl`.

2. **Опиши пулы серверов:**
   ```bash
   cp providers/hetzner/terraform.tfvars.example providers/hetzner/terraform.tfvars
   ```
   Обязательно укажи:
   - `location` — **один ДЦ для всех нод** (`nbg1` или `hel1`), чтобы RTT между нодами был `< 1 ms` (критично для `etcd` и синхронной репликации CNPG);
   - `ssh_key_names` — имя твоего SSH-ключа из Hetzner Console;
   - `ingress_allowed_cidrs` — IP-диапазоны origin-серверов Tencent Cloud (на момент первичного выпуска сертификатов HTTP-01 можно оставить `0.0.0.0/0`, либо настроить форвардинг `/.well-known/acme-challenge/*` через Tencent Cloud).

3. **Создай серверы и сгенерируй `ansible/inventory.yml`:**
   ```bash
   make tofu-init
   make tofu-plan
   make tofu-apply
   make tofu-output   # покажет список ingress_origins для добавления в Tencent Cloud
   ```

### Вариант B: Любой другой хостер / Bare-Metal (без Hetzner и OpenTofu)

```bash
cp providers/baremetal/inventory.example.yml ansible/inventory.yml
# пропиши реальные IP, роли и (если нет приватной сети) cilium_wireguard_encryption: true
```

### Общий шаг для обоих вариантов: запуск Ansible

```bash
cp ansible/group_vars/all.example.yml ansible/group_vars/all.yml
# проверь k3s_version, firewall_ingress_allowed_ipv4, platform_git_repo_url

make ansible-deps
make ansible-ping
make ansible-site
make kubeconfig      # или: make kubeconfig API_HOST=<cp-1-tailscale-ip>
# Порт 6443 закрыт на публичных IP — при локальном kubeconfig открой SSH-туннель в другом терминале:
#   ssh -N -L 6443:127.0.0.1:6443 root@<cp-1-public-ip>
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide
```

После `make ansible-site` на кластере уже крутятся:
- HA `k3s` с embedded `etcd`,
- `Argo CD`, который сам выкатывает платформенные Helm-чарты из `platform/apps/`:

| Компонент | Официальный Helm-чарт | Версия | Назначение |
| --- | --- | --- | --- |
| **Cilium CNI** | `cilium/cilium` | `1.20.6` | eBPF-сеть, замена `kube-proxy`, WireGuard, `NetworkPolicy`, **Hubble UI** |
| **CloudNativePG** | `cloudnative-pg/cloudnative-pg` | `0.30.0` | Оператор HA PostgreSQL 18.1 |
| **Altinity ClickHouse** | `altinity/altinity-clickhouse-operator` | `0.28.0` | Оператор HA ClickHouse + Keeper |
| **Traefik** | `traefik/traefik` | `43.3.1` | Ingress `DaemonSet` на `hostPort: 80/443` + плагин `traefik-real-ip` (EdgeOne/CF) |
| **Node Feature Discovery** | `kubernetes-sigs/node-feature-discovery` | `0.20.1` | Авто-лейблы CPU/hardware (`cpu-cpuid.AVX2=true` и др.) |
| **cert-manager** | `jetstack/cert-manager` | `v1.21.4` | Let's Encrypt TLS в общих K8s `Secret` |
| **Descheduler** | `descheduler/descheduler` | `0.37.0` | Авто-ребалансировка подов при добавлении нод |
| **VictoriaMetrics Stack** | `victoriametrics/victoria-metrics-k8s-stack` | `0.100.2` | `VMSingle` + `VMAgent` + `node-exporter` + `kube-state-metrics` + **общая Grafana** |
| **VictoriaLogs** | `victoriametrics/victoria-logs-single` | `0.13.15` | Общее хранилище логов (~80 MiB RAM) |
| **VictoriaTraces** | `victoriametrics/victoria-traces-single` | `0.1.13` | Общее хранилище OTLP-трейсов (`:4317` gRPC / `:10428` HTTP + Jaeger для Grafana) |
| **Grafana Alloy** | `grafana/alloy` | `1.17.0` | DaemonSet сборщик логов всех подов → VictoriaLogs |

### Настройка Tencent Cloud (порты 80 / 443)

1. В Tencent Cloud EdgeOne / CDN создай **Origin Group** и добавь туда IP из `make tofu-output` (`ingress_origins`), включи health check на порт 80/443.
2. В [`platform/apps/traefik.yaml`](platform/apps/traefik.yaml) добавь реальные origin CIDR Tencent Cloud в `ports.web.forwardedHeaders.trustedIPs` и `ports.websecure.forwardedHeaders.trustedIPs` — тогда приложения будут видеть реальные IP пользователей (`X-Forwarded-For`).
3. После проверки работы закрой прямой доступ в обход Tencent Cloud: пропиши те же CIDR в `ingress_allowed_cidrs` (`terraform.tfvars`) и `firewall_ingress_allowed_ipv4` (`ansible/group_vars/all.yml`).
4. В [`platform/cert-manager-issuers/cluster-issuers.yaml`](platform/cert-manager-issuers/cluster-issuers.yaml) замени `admin@example.com` на свой email.

---

## Multi-Tenant Argo CD (общий на `satont` и `lexot`)

Разграничение прав описано декларативно в:
- [`platform/argocd-config/argocd-cm.yaml`](platform/argocd-config/argocd-cm.yaml) — список локальных аккаунтов (`satont`, `lexot`),
- [`platform/argocd-config/argocd-rbac-cm.yaml`](platform/argocd-config/argocd-rbac-cm.yaml) — RBAC (`policy.default: ""` — по умолчанию всё запрещено),
- [`platform/tenants/tenant-owner.yaml`](platform/tenants/tenant-owner.yaml) и [`platform/tenants/tenant-lexot.yaml`](platform/tenants/tenant-lexot.yaml) — отдельные `Namespace`, `AppProject`, `ResourceQuota` и `LimitRange`.

### Что видит и может `lexot`
- Логинится под своим логином/паролем в общий Argo CD UI.
- Видит **только** свой проект `tenant-lexot` и свои приложения в namespace `lexot`.
- **Не видит** платформу, чужие приложения, чужие секреты и логи.
- **Не может** создавать cluster-scoped ресурсы (`ClusterRole`, `Namespace`, `StorageClass`), менять свою `ResourceQuota` / `LimitRange` / `NetworkPolicy` или запускать `privileged`/`hostPath`/`hostNetwork` поды (на namespace включён `pod-security.kubernetes.io/enforce: baseline`, а в Traefik отключён `allowCrossNamespace`).
- **Не может** стучаться к cloud metadata (`169.254.169.254`), Tailscale (`100.64.0.0/10`) и другим namespace (Cilium eBPF `NetworkPolicy`).
- **Может** полноценно деплоить свои `Deployment`/`StatefulSet`, `Traefik IngressRoute`, `cert-manager Certificate` и даже собственный `CNPG Cluster` внутри namespace `lexot`.

### Как выдать пароли после бутстрапа (пароли НЕ хранятся в git)

1. Получи временный пароль встроенного `admin`:
   ```bash
   kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
   ```
2. Пробрось UI локально (или открой через `IngressRoute` из [`platform/argocd-config/ingressroute.example.yaml`](platform/argocd-config/ingressroute.example.yaml)):
   ```bash
   kubectl -n argocd port-forward svc/argocd-server 8080:80
   ```
3. Залогинься как `admin` и задай пароли обоим аккаунтам:
   ```bash
   argocd login localhost:8080 --insecure --username admin
   argocd account update-password --account satont --new-password '<твой-надёжный-пароль>'
   argocd account update-password --account lexot --new-password '<пароль-lexot>'
   ```
4. В [`platform/tenants/tenant-lexot.yaml`](platform/tenants/tenant-lexot.yaml) проверь/укажи реальный GitHub/GitLab URL репозиториев `lexot` в `sourceRepos` и при необходимости подправь `ResourceQuota`.

---

## Общие HA Базы данных (`namespace: databases`)

Слой [`platform/databases/`](platform/databases/) разворачивает один отказоустойчивый пул БД на весь кластер:
- **3× CloudNativePG PostgreSQL 18.1 (`main-pg`)** — SYNC `ANY 1` (RPO=0) на выделенных `role=db` нодах (`3× CX33`, 4 vCPU / 8 GB / 80 GB NVMe), декларативные роли и базы (`owner`, `lexot`) + готовый блок `barmanObjectStore` / `ScheduledBackup` в S3.
- **PgDog `DaemonSet` (`pgdog.databases.svc:6432`)** — по 1 поду на каждом воркере (`trafficDistribution: PreferSameNode`), масштабируется автоматически при добавлении воркеров, не мешает `drain` и не тратит RAM на `db`-нодах.
- **2× ClickHouse Active-Active (`main-ch`) + 3× ClickHouse Keeper (`main-chk`)** — на тех же `3× role=db` нодах, 0 секунд простоя при падении любой ноды, нативная привязка `zookeeper.keeper.name: main-chk`, PDB на оба кластера, встроенный `default` user закрыт на `127.0.0.1`/`::1`.

### Первичная заливка секретов БД (до синхронизации `databases`)
```bash
# Скопируй platform/databases/secrets.example.yaml, подставь реальные пароли (и SHA-256 для ClickHouse)
# и примени напрямую в кластер (либо зашифруй через SOPS + age — KSOPS в argocd-repo-server
# уже подключён и автоматически расшифрует *.sops.yaml, когда сидирован Secret argocd/sops-age).
kubectl create namespace databases --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f /path/to/local/databases-secrets.yaml
```

### Адреса подключения из любого namespace
- **PostgreSQL через PgDog (пулинг + RW-split):** `postgres://<user>:<pass>@pgdog.databases.svc:6432/<db>`
- **PostgreSQL напрямую (для миграций / `LISTEN/NOTIFY`):** `postgres://<user>:<pass>@main-pg-rw.databases.svc:5432/<db>`
- **ClickHouse (HTTP / Native):** `clickhouse-main-ch.databases.svc:8123` / `:9000`
  *(Базы создавай с `ENGINE = Replicated('/clickhouse/databases/<db>', '{shard}', '{replica}')`, а таблицы с `ENGINE = ReplicatedMergeTree()` — тогда DDL и данные реплицируются на обе ноды автоматически.)*

---

## Общая Observability (`namespace: observability`)

Устанавливается автоматически через Helm-чарты `victoria-metrics-k8s-stack`, `victoria-logs-single`, `victoria-traces-single` и `alloy`:
- В **Grafana** уже из коробки подключены `VictoriaMetrics` (с готовыми K8s/Node/Pod дашбордами), `VictoriaLogs` и `VictoriaTraces` (Jaeger API).
- Приложения шлют OTLP-трейсы на `victoria-traces.observability.svc:4317` (gRPC) или `http://victoria-traces.observability.svc:10428/insert/opentelemetry/v1/traces` (HTTP).
- Пароль встроенного `admin` Grafana берётся из секрета чарта:
  ```bash
  kubectl -n observability get secret vm-grafana -o jsonpath='{.data.admin-password}' | base64 -d; echo
  ```
- **Hubble UI (живая карта трафика Cilium):**
  ```bash
  kubectl -n kube-system port-forward svc/hubble-ui 12000:80
  # открыть http://localhost:12000
  ```
- В Grafana создай пользователей `satont` (`Admin`) и `lexot` (`Viewer` на общую папку Kubernetes + `Editor` на свою папку `lexot`; при необходимости жёсткой изоляции логов вынеси `lexot` во вторую Organization с заголовком `AccountID` в VictoriaLogs datasource).

---

## Day-2 операции: добавление, удаление, замена и апгрейд нод

> **Почему `for_each`, а не `count`:** в `providers/hetzner/terraform.tfvars` каждая нода задаётся по явному имени (`wk-1`, `wk-2`, ...). Удаление `wk-2` никогда не пересоздаст `wk-3` и `wk-4`.

### Добавить нового воркера (`wk-5`)
1. Добавь `wk-5 = { private_ip = "10.0.2.35" }` в `node_pools.workers.nodes` (`terraform.tfvars`) и запусти `make tofu-apply` *(на bare-metal — просто допиши строку в `ansible/inventory.yml`)*.
2. Введи ноду в кластер:
   ```bash
   make ansible-add NODE=wk-5
   ```
3. `DaemonSet`'ы (`traefik`, мониторинг) приедут за ~5 секунд, а `descheduler` в течение 15 минут сам мягко перебалансирует часть stateless-подов на новую ноду.
4. Если `wk-5` — ingress-нода, добавь её IP из `make tofu-output` в Origin Group Tencent Cloud.

### Безопасно удалить воркер (`wk-4`)
**Всегда сначала выводи ноду через Ansible, и только потом удаляй VM через OpenTofu:**
```bash
# 1. Убери IP wk-4 из Origin Group Tencent Cloud (если это ingress-нода)
# 2. Мягкий drain (с учётом PDB) + удаление из K8s + uninstall k3s:
make ansible-remove NODE=wk-4
# 3. Удали wk-4 из providers/hetzner/terraform.tfvars и примени:
make tofu-apply
```

### Заменить DB-ноду без даунтайма (например, переезд `db-2` на `cx43`)
1. Добавь новую ноду `db-4` (`make tofu-apply && make ansible-add NODE=db-4`).
2. Если `db-2` сейчас Primary в Postgres — сделай плановый switchover (~3 сек).
3. Удали старый инстанс CNPG (`kubectl cnpg destroy main-pg 2`) → CNPG сам поднимет реплику на `db-4` и склонирует базу. Если на `db-2` также был под ClickHouse/Keeper — дождись ресинхронизации реплики на `db-4`.
4. Дождись `healthy` и удали `db-2` (`make ansible-remove NODE=db-2` → убрать из `tfvars` → `make tofu-apply`).

### Заменить Control Plane ноду (`cp-2`)
Меняй **строго по одной ноде**, чтобы в `etcd` всегда оставалось минимум 2 из 3 живых серверов: `make ansible-remove NODE=cp-2` (k3s сам выводит удалённый узел из `etcd`), затем удали `cp-2` и добавь `cp-4`.

### Rolling-обновление k3s
Поменяй `k3s_version` в `ansible/group_vars/all.yml` и выполни:
```bash
make ansible-upgrade-k3s
```

---

## Безопасность публичного репозитория

Перед каждым пушем проверяй:
```bash
make check-clean
```

В публичном GitHub **никогда** не должно быть:
- `.env`, `*.tfstate*`, `backend.hcl`, `terraform.tfvars` (реального), `ansible/inventory.yml`, `ansible/group_vars/all.yml`, `kubeconfig`, `*.age`.
- Все они уже добавлены в [`.gitignore`](.gitignore). В репозитории хранятся только чистые `*.example` шаблоны и декларативные K8s-манифесты без секретов.
