# k8s-infra

Универсальный, независимый от облачного провайдера и количества серверов шаблон HA-кластера Kubernetes (**Debian + k3s + CloudNativePG + Traefik + cert-manager + Multi-Tenant Argo CD**).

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
│   │   ├── k3s/                # HA k3s (1/3/5 CP + любые пулы postgres/workers), vxlan или wireguard-native
│   │   └── argocd/             # установка Argo CD, SOPS age-ключ, root App-of-Apps
│   ├── site.yml                # первичная установка или добавление новых нод (--limit)
│   ├── remove-node.yml         # безопасный drain + защита от потери etcd/CNPG + удаление ноды
│   └── upgrade-k3s.yml         # rolling-обновление k3s по 1 ноде без даунтайма
└── platform/                   # Слой 3 (100% чистый K8s, катится через Argo CD)
    ├── apps/                   # App-of-Apps: Argo CD config, tenants, CNPG, Traefik, cert-manager, descheduler
    ├── argocd-config/          # локальные аккаунты и строгий multi-tenant RBAC
    ├── tenants/                # изолированные Namespace + AppProject + ResourceQuota (владелец + друг)
    ├── cert-manager-issuers/   # Let's Encrypt HTTP-01 ClusterIssuers (общие TLS Secret'ы для всех Traefik)
    └── examples/               # шаблоны CNPG Cluster (PG 18.1 под NVMe) и Traefik IngressRoute + TLS
```

---

## Сетевая схема (прямой трафик Tencent Cloud по 80/443)

Кластер рассчитан на работу **без облачного Load Balancer** (чтобы не зависеть от провайдера) — внешний трафик от **Tencent Cloud (EdgeOne / CDN)** идёт напрямую на порты **80/443** ingress-нод:

```text
Internet ──▶ Tencent Cloud EdgeOne / CDN
                    │  HTTP/HTTPS :80 / :443 (active-active origin group + health checks)
                    ▼
        ┌───────────────────────────────────────────────┐
        │ Ingress-ноды (лейбл ingress=true)             │
        │ Traefik DaemonSet (hostPort: 80 / 443)        │
        │ + cert-manager (TLS в K8s Secrets)            │
        └───────────────────┬───────────────────────────┘
                            │ Private Network (10.0.2.0/24) или WireGuard
          ┌─────────────────┴─────────────────┐
          ▼                                   ▼
   Workers (apps)                   3× CNPG Postgres (NVMe)
   [role=workers]                   [role=postgres, taint NoSchedule]
                                    SYNC ANY 1 (RPO=0) + WAL → S3
```

- **Traefik** крутится как `DaemonSet` **только на нодах с `ingress: true`** (по умолчанию — воркеры; при желании можно перенести на `control_plane`, просто переставив `ingress = true` в `tfvars` — toleration уже добавлен).
- **Нет проблемы `acme.json` на нескольких Traefik:** TLS-сертификаты выпускает `cert-manager` и кладёт в Kubernetes `Secret`, откуда их читают все реплики Traefik.
- **Опционально:** если когда-нибудь понадобится Hetzner Load Balancer (`LB11`), в `providers/hetzner/terraform.tfvars` достаточно включить `create_load_balancer = true`.
- **Если переезжаешь на хостера без Private Network:** в `inventory.yml` выставляешь `k3s_flannel_backend: wireguard-native` — k3s сам шифрует весь меж-нодовый трафик поверх публичных IP.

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
| `SOPS_AGE_KEY_FILE` | Опционально | Путь к локальному приватному age-ключу для сидирования `argocd/sops-age` |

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
# пропиши реальные IP, роли и (если нет приватной сети) k3s_flannel_backend: wireguard-native
```

### Общий шаг для обоих вариантов: запуск Ansible

```bash
cp ansible/group_vars/all.example.yml ansible/group_vars/all.yml
# проверь k3s_version, firewall_ingress_allowed_ipv4, platform_git_repo_url

make ansible-deps
make ansible-ping
make ansible-site
make kubeconfig
export KUBECONFIG=$PWD/kubeconfig
kubectl get nodes -o wide
```

После `make ansible-site` на кластере уже крутятся:
- HA `k3s` с embedded `etcd`,
- `Argo CD`, который сам выкатывает `cnpg-operator`, `traefik`, `cert-manager`, `descheduler` и namespace'ы тенантов из `platform/apps/`.

### Настройка Tencent Cloud (порты 80 / 443)

1. В Tencent Cloud EdgeOne / CDN создай **Origin Group** и добавь туда IP из `make tofu-output` (`ingress_origins`), включи health check на порт 80/443.
2. В [`platform/apps/traefik.yaml`](platform/apps/traefik.yaml) добавь реальные origin CIDR Tencent Cloud в `ports.web.forwardedHeaders.trustedIPs` и `ports.websecure.forwardedHeaders.trustedIPs` — тогда приложения будут видеть реальные IP пользователей (`X-Forwarded-For`).
3. После проверки работы закрой прямой доступ в обход Tencent Cloud: пропиши те же CIDR в `ingress_allowed_cidrs` (`terraform.tfvars`) и `firewall_ingress_allowed_ipv4` (`ansible/group_vars/all.yml`).
4. В [`platform/cert-manager-issuers/cluster-issuers.yaml`](platform/cert-manager-issuers/cluster-issuers.yaml) замени `admin@example.com` на свой email.

---

## Multi-Tenant Argo CD (общий на тебя и друга)

Разграничение прав описано декларативно в:
- [`platform/argocd-config/argocd-cm.yaml`](platform/argocd-config/argocd-cm.yaml) — список локальных аккаунтов (`satont`, `friend`),
- [`platform/argocd-config/argocd-rbac-cm.yaml`](platform/argocd-config/argocd-rbac-cm.yaml) — RBAC (`policy.default: ""` — по умолчанию всё запрещено),
- [`platform/tenants/tenant-owner.yaml`](platform/tenants/tenant-owner.yaml) и [`platform/tenants/tenant-friend.yaml`](platform/tenants/tenant-friend.yaml) — отдельные `Namespace`, `AppProject`, `ResourceQuota` и `LimitRange`.

### Что видит и может друг (`friend`)
- Логинится под своим логином/паролем в общий Argo CD UI.
- Видит **только** свой проект `tenant-friend` и свои приложения в namespace `friend`.
- **Не видит** платформу, чужие приложения, чужие секреты и логи.
- **Не может** создавать cluster-scoped ресурсы (`ClusterRole`, `Namespace`, `StorageClass`) и менять свою `ResourceQuota` / `LimitRange`.
- **Может** полноценно деплоить свои `Deployment`/`StatefulSet`, `Traefik IngressRoute`, `cert-manager Certificate` и даже собственный `CNPG Cluster` внутри namespace `friend`.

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
   argocd account update-password --account friend --new-password '<пароль-друга>'
   ```
4. В [`platform/tenants/tenant-friend.yaml`](platform/tenants/tenant-friend.yaml) укажи реальный GitHub/GitLab URL репозиториев друга в `sourceRepos` и при необходимости подправь `ResourceQuota`.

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

### Заменить Postgres-ноду без даунтайма (например, переезд `pg-2` на другой тариф)
1. Добавь новую ноду `pg-4` (`make tofu-apply && make ansible-add NODE=pg-4`).
2. Если `pg-2` сейчас Primary — сделай плановый switchover (~3 сек).
3. Удали старый инстанс CNPG (`kubectl cnpg destroy <cluster> 2`) → CNPG сам поднимет реплику на `pg-4` и склонирует базу.
4. Дождись `3/3 healthy` и удали `pg-2` (`make ansible-remove NODE=pg-2` → убрать из `tfvars` → `make tofu-apply`).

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
