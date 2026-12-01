# DeployHub — Technical Whitepaper (Draft)

## Metadata

| Field | Value |
| :--- | :--- |
| **Project Name** | DeployHub |
| **Subtitle** | Modern Self-Service Developer Platform (PaaS) — *"From Source Code to Production URL on Kubernetes — Zero Infrastructure Friction."* |
| **Primary Author** | AdityaPatra-dev `<adityapatraraj@gmail.com>` |
| **Repo URL** | https://github.com/AdityaPatra-dev/DeployHub.git |
| **Production Release** | `v0.1.0` (application `version="0.1.0"` in `backend/app/main.py`; Helm `appVersion: "0.1.0"`). No Git tags exist; `git describe --tags --always` resolves to commit `a315163`. |
| **Software Architecture** | Control-plane / data-plane split: a Python 3.12 FastAPI control plane that orchestrates Docker builds, an OCI container registry, and a Kubernetes data plane. |
| **Target Environment** | Linux host with Python 3.12+, Docker Engine, and a Kubernetes cluster (Kind for local, AWS/EKS via Terraform for cloud). Container base images: `python:3.12-slim`, `node:22-slim`. |
| **License** | MIT — `Copyright (c) 2026 AdityaPatra-dev` |
| **Publication Date** | 2026-12-01 — Verified Engineering Specification |

**Document Scope:** This whitepaper is a fully repository-grounded specification of DeployHub as it exists at commit `a315163`, covering its deployment engine, service layer, infrastructure-as-code, CI/CD, and security posture. Every file path, symbol, CLI flag, dependency version, and commit hash cited here is taken directly from the repository; all performance characterizations that were not empirically measured in this environment are explicitly marked **qualitative**.

---

## Executive Summary, Quick Q&A & Decision Matrix

### Overview

DeployHub is an open-source, self-hosted Cloud Control Plane that turns a source repository into a running, health-checked container and (in the Kubernetes profile) a publicly routed HTTPS endpoint. It does not implement its own container runtime, scheduler, Git client, or monitoring system; instead it **orchestrates** proven tools — the `docker` CLI, `git`, `kubectl`, GitHub Container Registry (GHCR), Prometheus, and Grafana — behind a single deterministic deployment state machine (`QUEUED → CLONING → BUILDING → DEPLOYING → HEALTH_CHECK → RUNNING`, or `FAILED`). The codebase is deliberately small (65 tracked files excluding the virtualenv) and is split into a reusable `app.engine` package (the actual deployment engine), a `app.services` layer (Kubernetes + registry), a FastAPI control-plane API, Helm charts, Terraform modules, and GitHub Actions workflows.

### The Core Concept: How it Works in 30 Seconds

You hand DeployHub a repository (a remote Git URL or a local directory). It **clones** the repo, **detects** the runtime (Dockerfile → `package.json` → `requirements.txt`/`pyproject.toml`), **generates** a hardened Dockerfile if none exists, **builds** an image tagged with the commit SHA, **runs** it as an isolated non-root container with CPU/memory/PID limits, and **polls** the app's `/health` endpoint until it returns 2xx — then prints a live URL. In the Kubernetes profile the same build is pushed to GHCR and applied as a `Deployment` + `Service` + `Ingress` + `Secret` bundle in a per-app namespace.

### Decision Matrix

| Mode / Profile | Underlying Technology | Ideal Use Case | Performance Profile |
| :--- | :--- | :--- | :--- |
| **Docker Engine (local)** | `docker build` / `docker run` via `subprocess` (`app/engine/builder.py`, `runner.py`) | Single-host development, CI smoke tests, demos (`make demo-python`) | Qualitative: bounded to `--memory 512m`, `--cpus=0.5`, `--pids-limit 256`; host port selected from `32000–40000`. No benchmark measured. |
| **Kubernetes (Kind / EKS)** | Dynamically generated manifests applied with `kubectl apply` (`app/services/kubernetes.py`) | Multi-tenant PaaS with rolling updates and ingress routing | Qualitative: `replicas` configurable (default 1), RollingUpdate `maxSurge:1 / maxUnavailable:0`, requests `100m/128Mi`, limits `500m/512Mi`. No benchmark measured. |
| **Container Registry (GHCR / OCI)** | `docker login` + `docker push` with retry/backoff (`app/services/registry.py`) | Immutable, reproducible image distribution and rollback | Qualitative: commit-SHA tags, up to `max_retries=2` with `2*attempt` backoff. Throughput not measured. |
| **Terraform AWS IaC** | `hashicorp/aws ~> 5.0` (`infrastructure/terraform/`) | Provisioning the cloud VPC/subnet/security-group substrate | Qualitative: single VPC (`10.0.0.0/16`), one public subnet, one security group. Provisioning time not measured. |

### Quick Q&A

**Q1 — What exactly does DeployHub build on top of?**
It is an orchestration layer only. It shells out to `docker`, `git`, and `kubectl` and generates standard OCI/Kubernetes primitives — it does not replace any of them (see `docs/architecture.md` §1).

**Q2 — How does it decide what kind of app it is deploying?**
`app/engine/detector.py` applies a fixed precedence: `Dockerfile` first (parsing `EXPOSE` for the port, default `8080`), then `package.json` (Node, port `3000`, `npm start`), then `requirements.txt`/`pyproject.toml` (Python, port `8000`, `python main.py`). A repo containing both Node and Python markers with no Dockerfile is rejected as **ambiguous**.

**Q3 — Is it secure by default?**
Yes for the container boundary: every generated container runs as numeric UID `10001`, with `--security-opt no-new-privileges`, dropped capabilities (`drop: ["ALL"]`), `allowPrivilegeEscalation: False`, and CPU/memory/PID limits. Kubernetes adds per-app namespaces, a default-deny `NetworkPolicy`, and a `ResourceQuota`.

**Q4 — How do I run it right now?**
`make venv` then `make demo-python` (or `demo-node` / `demo-docker`), or `PYTHONPATH=backend python -m app.engine.cli deploy ./examples/python-app --name python-demo`. The CLI exposes `deploy`, `stop`, and `logs` subcommands.

**Q5 — What is actually tested and passing?**
The repository's CI (`test.yml`) runs `test_detector.py`, `test_templates.py`, `test_registry.py`, `test_kubernetes.py`, and `test_api_health.py`. In this environment that suite reports **19 passed** (the README badge cites 20/20 including the Docker-dependent `test_engine.py` e2e set).

---

## Chapter 1: The Problem Space

### 1.1 The Deployment Friction Gap

Turning raw application code into a secure, running cloud service requires a developer to master multi-stage Dockerfiles, registry authentication, hundreds of lines of Kubernetes YAML (`Deployment`, `Service`, `Ingress`, `Secret`, `ConfigMap`, `ResourceQuota`), reverse-proxy and TLS routing, health probes, and CI/CD with zero-downtime rollouts. This is the problem statement recorded in `README.md` §1.

### 1.2 The Cost and Lock-in of Commercial PaaS

Commercial platforms (Render, Railway, Heroku) remove that friction but impose monthly cost markups, compute ceilings, and proprietary lock-in. DeployHub's stated philosophy is that *"developers should care exclusively about their application code, not the underlying cloud infrastructure required to serve it"* (`README.md`), while remaining fully self-hosted on standard OCI and Kubernetes primitives.

### 1.3 The Orchestration-Not-Reinvention Thesis

`docs/architecture.md` §1 makes the design thesis explicit: DeployHub *"does not build its own container runtime, scheduler, Git implementation, or monitoring system. Its value is the orchestration between them."* The problem space is therefore not "build a scheduler" but "connect GitHub → Docker → Registry → Kubernetes → Monitoring into one deterministic workflow."

### 1.4 The Multi-Tenancy and Isolation Requirement

Because the platform executes user-supplied code, isolation is a first-class problem. The repository addresses it with per-user/per-app Kubernetes namespaces (`app-<name>`), a `default-deny-and-isolate` `NetworkPolicy`, and an `app-tenant-quota` `ResourceQuota` (`infrastructure/kubernetes/security/`).

---

## Chapter 2: Core Mechanics & System Architecture

### 2.1 The Deployment State Machine

The heart of the system is `DeploymentOrchestrator.deploy()` in `backend/app/engine/orchestrator.py`. It walks a deterministic state machine and records a timestamped log line at every transition:

```python
result.status = DeploymentStatus.CLONING
commit_sha, clone_msg = clone_repository(
    repository=config.repository, branch=config.branch,
    target_dir=workspace, timeout_seconds=settings.DEFAULT_CLONE_TIMEOUT,
)
...
result.status = DeploymentStatus.BUILDING
image_tag = f"deployhub/{project_name}:{commit_sha}"
build_logs = build_image(build_dir=workspace, image_tag=image_tag,
                         timeout_seconds=config.build_timeout_seconds, ...)
...
result.status = DeploymentStatus.DEPLOYING
host_port = find_free_port(host=settings.HOST_BIND_IP,
                           start_port=settings.PORT_RANGE_START,
                           end_port=settings.PORT_RANGE_END)
...
result.status = DeploymentStatus.HEALTH_CHECK
wait_for_healthy(host=settings.HOST_BIND_IP, port=host_port,
                 health_path=config.health_path, container_name_or_id=container_name,
                 timeout_seconds=config.health_timeout_seconds)
result.status = DeploymentStatus.RUNNING
```

The states are enumerated in `backend/app/engine/models.py`: `QUEUED, CLONING, BUILDING, PUSHING, DEPLOYING, HEALTH_CHECK, RUNNING, FAILED, STOPPED`.

> **CRITICAL — Deterministic Failure Attribution:** Every stage is wrapped in typed exception handlers (`CloningError`, `ProjectDetectionError`, `BuildError`, `RunnerError`, `HealthCheckError`) that route to `_fail()`, which records `failure_stage` and `error_message`. This is what lets the CLI print exactly *where* a deployment broke instead of a generic "deploy failed."

### 2.2 Runtime Detection

`backend/app/engine/detector.py` enforces the precedence `Dockerfile → package.json → requirements.txt / pyproject.toml`. Dockerfile port is parsed from `EXPOSE`:

```python
match = re.search(r"^\s*EXPOSE\s+(\d+)", content, re.MULTILINE | re.IGNORECASE)
```

> **CRITICAL — Ambiguity Guard:** If both `package.json` and a Python config exist with no Dockerfile, detection raises `ProjectDetectionError("Ambiguous project type: ...")` rather than guessing. This prevents silent mis-builds of polyglot repos.

### 2.3 Secure Dockerfile Generation

`backend/app/engine/templates.py` emits a hardened Dockerfile per runtime and always writes a `.dockerignore` (excluding `.git`, `.env`, `.venv`, `node_modules`, caches). The Python template:

```dockerfile
FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
RUN useradd --uid 10001 --no-create-home appuser
USER 10001
ENV PORT={port}
EXPOSE {port}
CMD ["python", "main.py"]
```

The Node template uses `node:22-slim` and `npm ci --omit=dev` when a lockfile is present, else `npm install --omit=dev`.

> **CRITICAL — Non-Root by Construction:** Every generated image pins `USER 10001` (numeric UID) so the container passes Kubernetes `runAsNonRoot` admission and the platform's own security spec.

### 2.4 Build and Run Isolation

`builder.py` streams `docker build` output line-by-line to a callback and raises `BuildError` with the last 25 log lines on failure or timeout. `runner.py` constructs the `docker run` invocation with the full security envelope:

```python
cmd = ["docker", "run", "-d", "--name", container_name,
       "-p", f"{settings.HOST_BIND_IP}:{host_port}:{container_port}",
       "-e", f"PORT={container_port}",
       "--memory", memory_limit, f"--cpus={cpus_limit}",
       f"--pids-limit={pids_limit}",
       "--security-opt", "no-new-privileges"]
```

Defaults come from `app/config.py`: `CONTAINER_MEMORY_LIMIT="512m"`, `CONTAINER_CPUS_LIMIT=0.5`, `CONTAINER_PIDS_LIMIT=256`, `HOST_BIND_IP="127.0.0.1"`, port range `32000–40000`.

### 2.5 Health Checking with Crash Diagnostics

`health.py` polls the app's HTTP endpoint (and `/` as a fallback) every second until 2xx/3xx, but **aborts early** if the container exits:

```python
if container_name_or_id and not is_container_running(container_name_or_id):
    logs = get_container_logs(container_name_or_id, tail=50)
    raise HealthCheckError("Container stopped unexpectedly before becoming healthy: ...",
                           container_logs=logs)
```

> **CRITICAL — Fail Fast with Evidence:** On timeout or crash the `HealthCheckError` carries the last 50 container log lines, which `orchestrator._fail` appends to the user-facing error. This turns an opaque "unhealthy" into an actionable diagnostic.

### 2.6 The Kubernetes Service (Data Plane)

`backend/app/services/kubernetes.py` generates a five-primitive bundle — `Namespace`, `Secret` (base64 env), `Deployment`, `Service` (ClusterIP), `Ingress` (nginx) — and applies it with `kubectl apply -f -`. The container spec bakes in the security context and probes:

```python
"securityContext": {
    "allowPrivilegeEscalation": False,
    "runAsNonRoot": True, "runAsUser": 10001,
    "capabilities": {"drop": ["ALL"]},
},
"livenessProbe":  {"httpGet": {"path": config.health_path, "port": "http"}, ...},
"readinessProbe": {"httpGet": {"path": config.health_path, "port": "http"}, ...},
```

Namespace defaults to `app-<clean-name>`; ingress host is `<subdomain>.<base_domain>` (default base `localtest.me`).

### 2.7 The Container Registry Service

`backend/app/services/registry.py` produces immutable tags `<registry>/<user>/<project>:<sha7>` (or local `deployhub/<project>:<sha7>` when unconfigured), authenticates via `docker login --password-stdin`, and pushes with bounded retries:

```python
if attempt <= max_retries:
    time.sleep(2 * attempt)  # exponential backoff
```

When credentials are absent it degrades gracefully — `push_image` returns success with *"retained in local Docker cache"* — keeping local demos fully functional.

### 2.8 The Control-Plane API

`backend/app/main.py` is a FastAPI app (`title="DeployHub Control Plane API"`, `version="0.1.0"`) exposing `GET /`, `GET /health`, and a Prometheus-text `GET /metrics` that emits `deployhub_up 1`.

---

## Chapter 3: Comprehensive Technology Stack & Dependencies

### Stack Matrix

| Layer | Technology | Version / Pin (from repo) | Role |
| :--- | :--- | :--- | :--- |
| Language / Runtime | Python | `3.12` (Dockerfile `python:3.12-slim`; CI `python-version: "3.12"`) | Engine, services, control-plane API |
| Web framework | FastAPI | `fastapi>=0.110.0` | REST control plane |
| ASGI server | Uvicorn | `uvicorn[standard]>=0.28.0` | Serves the API |
| Data validation | Pydantic / pydantic-settings | `pydantic>=2.6.0`, `pydantic-settings>=2.2.0` | Models + `.env` settings |
| HTTP client | requests / httpx | `requests>=2.31.0`, `httpx>=0.27.0` | Health checks; TestClient |
| Kubernetes client | kubernetes | `kubernetes>=29.0.0` | Declared dependency (manifests applied via `kubectl`) |
| YAML | PyYAML | `pyyaml>=6.0.1` | Manifest (de)serialization |
| Testing | pytest / pytest-asyncio | `pytest>=8.0.0`, `pytest-asyncio>=0.23.0` | Unit + e2e suites |
| Container runtime | Docker Engine | `Dockerfile` `python:3.12-slim`; local `Docker 29.9.2` | Build + run |
| Orchestration | Kubernetes / Kind | `kind.x-k8s.io/v1alpha4`; `prom/prometheus:v2.50.0`, `grafana/grafana:10.3.3` | Data plane |
| Registry | GHCR / OCI | `ghcr.io` | Image storage |
| IaC | Terraform + AWS provider | `required_version >= 1.5.0`, `hashicorp/aws ~> 5.0` | Cloud substrate |
| Packaging | Helm | `apiVersion: v2`, `version 0.1.0` | Chart for the control plane |
| CI/CD | GitHub Actions | `actions/checkout@v4`, `setup-buildx-action@v3`, `build-push-action@v5`, `login-action@v3`, `aquasec/trivy:latest` | Test, build, scan, push, deploy |

### 3.1 Modular Architecture Breakdown

- **`backend/app/engine/`** — the framework-agnostic deployment engine: `models.py` (Pydantic state/config/result), `detector.py` (runtime detection), `templates.py` (Dockerfile generation), `cloner.py` (Git/local clone), `builder.py` (image build), `runner.py` (container lifecycle), `health.py` (HTTP health), `orchestrator.py` (state machine), `cli.py` (argparse CLI).
- **`backend/app/services/`** — cluster-facing adapters: `kubernetes.py` (`KubernetesService` + `kubernetes_service` singleton) and `registry.py` (`ContainerRegistryService` + `registry_service` singleton).
- **`backend/app/`** — control plane: `main.py` (FastAPI app), `config.py` (`Settings` via `pydantic-settings`).
- **`backend/tests/`** — six pytest modules covering detector, templates, engine e2e, kubernetes manifests, registry, and API health.
- **`examples/`** — three runnable sample apps: `python-app` (stdlib HTTP, port 8000), `node-app` (Node `http`, port 3000), `dockerfile-app` (custom `python:3.12-alpine` Dockerfile, port 8080).
- **`helm/deployhub/`** — Helm chart (`Chart.yaml`, `values.yaml`, templates for configmap/deployment/service/ingress).
- **`infrastructure/kubernetes/`** — `kind-config.yaml`, `setup-cluster.sh`, and `security/{network-policy,resource-quota}.yaml`.
- **`infrastructure/monitoring/`** — `prometheus.yaml`, `grafana.yaml`, and a Grafana dashboard JSON.
- **`infrastructure/terraform/`** — root `main.tf`/`provider.tf`/`variables.tf`/`outputs.tf` plus `modules/networking` and `modules/compute`.
- **`.github/workflows/`** — `test.yml`, `build.yml`, `deploy.yml`.

---

## Chapter 4: Exhaustive Repository File Structure & Module Breakdown

| File / Directory Path | Language / Type | Detailed Technical Description & Role |
| :--- | :--- | :--- |
| `README.md` | Markdown | Project overview, comparison table, Mermaid lifecycle/architecture diagrams, roadmap. |
| `LICENSE` | Text | MIT License, `Copyright (c) 2026 AdityaPatra-dev`. |
| `Makefile` | Make | Targets: `venv`, `test`, `test-unit/-k8s/-registry/-e2e`, `demo-python/-node/-docker`, `cluster-setup`, `monitoring-up`, `clean`. |
| `.env.example` | Dotenv | Sample env: `DATABASE_URL`, `REDIS_URL`, `SECRET_KEY`, `REGISTRY_URL=ghcr.io`, `BASE_DOMAIN=localtest.me`, timeouts. |
| `.gitignore` / `.gitattributes` | Config | Ignore rules for venv, caches, `.env`, secrets; attribute normalization. |
| `DeployHub_Development_Specification.md` | Markdown | Full development specification (requirements, phases). |
| `DeployHub_Notion_Project_Proposal.md` | Markdown | Notion project proposal / planning document. |
| `docs/architecture.md` | Markdown | Architecture doc: components, data model, state machine, security, design decisions, phase evolution. |
| `backend/requirements.txt` | Python deps | Pinned-minimum deps (fastapi, uvicorn, pydantic, kubernetes, pyyaml, httpx, pytest, etc.). |
| `backend/Dockerfile` | Dockerfile | `python:3.12-slim`, installs `curl`/`git`, non-root UID 10001, Uvicorn entrypoint on `0.0.0.0:8000`. |
| `backend/app/__init__.py` | Python | Package marker. |
| `backend/app/main.py` | Python | FastAPI control-plane app; `/`, `/health`, `/metrics` (`deployhub_up 1`). |
| `backend/app/config.py` | Python | `Settings(BaseSettings)`: paths, `HOST_BIND_IP`, port range `32000–40000`, timeouts, container limits. |
| `backend/app/engine/__init__.py` | Python | Engine package marker. |
| `backend/app/engine/models.py` | Python | `DeploymentStatus`, `ProjectType` enums; `ProjectDetectionResult`, `DeploymentConfig`, `DeploymentLogEntry`, `DeploymentResult` models. |
| `backend/app/engine/detector.py` | Python | `detect_project()` precedence logic; `extract_exposed_port()`; `ProjectDetectionError`. |
| `backend/app/engine/templates.py` | Python | `generate_dockerfile()`; Python/Node Dockerfile templates; `.dockerignore` content. |
| `backend/app/engine/cloner.py` | Python | `clone_repository()` — local copy or `git clone --depth 1 --branch`; `CloningError`. |
| `backend/app/engine/builder.py` | Python | `build_image()` — streams `docker build`; `BuildError` with log tail. |
| `backend/app/engine/runner.py` | Python | `find_free_port()`, `run_container()` (hardened flags), `stop_container()`, `get_container_logs()`, `is_container_running()`. |
| `backend/app/engine/health.py` | Python | `wait_for_healthy()` polling + early crash abort; `HealthCheckError` with logs. |
| `backend/app/engine/orchestrator.py` | Python | `DeploymentOrchestrator.deploy()` state machine; `_fail()`, `_infer_project_name()`. |
| `backend/app/engine/cli.py` | Python | `argparse` CLI: `deploy`/`stop`/`logs`; colored status output; exit codes. |
| `backend/app/services/__init__.py` | Python | Services package marker. |
| `backend/app/services/kubernetes.py` | Python | `KubernetesService`: manifest generation + `apply_manifests`/`wait_for_rollout`/`get_pod_logs`/`delete_app`; `K8sDeployConfig`/`K8sDeployResult`. |
| `backend/app/services/registry.py` | Python | `ContainerRegistryService`: `format_image_tag`, `login`, `push_image` with retry; `RegistryError`. |
| `backend/tests/test_detector.py` | Python | 7 tests: Python/Node/Dockerfile detection, ambiguity, unsupported, EXPOSE parsing. |
| `backend/tests/test_templates.py` | Python | 2 tests: generated Python/Node Dockerfiles contain base image, `USER 10001`, `EXPOSE`, `.dockerignore`. |
| `backend/tests/test_engine.py` | Python | E2e: deploy the three sample apps and assert live `/health`; unsupported-project failure. |
| `backend/tests/test_kubernetes.py` | Python | 3 tests: full bundle structure/security/probes, multi-doc YAML validity, custom ns/subdomain. |
| `backend/tests/test_registry.py` | Python | 4 tests: local vs GHCR tag formatting, unconfigured push/login fallbacks. |
| `backend/tests/test_api_health.py` | Python | 3 tests via `TestClient`: `/`, `/health`, `/metrics`. |
| `examples/python-app/main.py` | Python | Stdlib `HTTPServer` app on `PORT` (8000); `/`, `/health` return JSON. |
| `examples/python-app/requirements.txt` | Python deps | `requests>=2.31.0`. |
| `examples/node-app/index.js` | JavaScript | Node `http` server on `PORT` (3000); `/`, `/health` JSON. |
| `examples/node-app/package.json` | JSON | `node-sample-app`, `start: node index.js`, no deps. |
| `examples/dockerfile-app/Dockerfile` | Dockerfile | `python:3.12-alpine`, UID 10001, `PORT=8080`, `EXPOSE 8080`. |
| `examples/dockerfile-app/app.py` | Python | Stdlib HTTP app on `PORT` (8080). |
| `.github/workflows/test.yml` | YAML | Python 3.12 + pip cache; runs detector/templates/registry/kubernetes/api-health tests. |
| `.github/workflows/build.yml` | YAML | Buildx build of `./backend`, Trivy scan, GHCR login + push (SHA + `latest`); `workflow_dispatch`. |
| `.github/workflows/deploy.yml` | YAML | Triggered on build success; base64 kubeconfig; Helm rollout (commented). |
| `helm/deployhub/Chart.yaml` | YAML | Helm chart `deployhub`, `version 0.1.0`, `appVersion "0.1.0"`. |
| `helm/deployhub/values.yaml` | YAML | `replicaCount: 2`, image `ghcr.io/adityapatra-dev/deployhub:latest`, ingress `api.deployhub.live`, resources, env, postgres/redis. |
| `helm/deployhub/templates/deployment.yaml` | YAML (templated) | Deployment from values; `envFrom` configmap; resource `toYaml`. |
| `helm/deployhub/templates/service.yaml` | YAML (templated) | ClusterIP service on `service.port` → `http`. |
| `helm/deployhub/templates/ingress.yaml` | YAML (templated) | Conditional nginx Ingress from `ingress.hosts`. |
| `helm/deployhub/templates/configmap.yaml` | YAML (templated) | ConfigMap from `env` map. |
| `infrastructure/kubernetes/kind-config.yaml` | YAML | Kind cluster `deployhub`; `ingress-ready=true`; host port maps 80/443. |
| `infrastructure/kubernetes/setup-cluster.sh` | Bash | Creates Kind cluster, sets context, installs ingress-nginx, waits for controller. |
| `infrastructure/kubernetes/security/network-policy.yaml` | YAML | `default-deny-and-isolate`: ingress only from `ingress-nginx` on 8000/3000/8080; egress DNS + internet (RFC1918 excepted). |
| `infrastructure/kubernetes/security/resource-quota.yaml` | YAML | `app-tenant-quota`: CPU/mem requests+limits, `pods: "10"`, no LB/NodePort services. |
| `infrastructure/monitoring/prometheus.yaml` | YAML | `monitoring` ns, config (15s scrape), `prom/prometheus:v2.50.0` Deployment + Service. |
| `infrastructure/monitoring/grafana.yaml` | YAML | Datasource config, `grafana/grafana:10.3.3` Deployment + Service (admin/admin). |
| `infrastructure/monitoring/dashboards/deployhub-dashboard.json` | JSON | Grafana dashboard (e.g., CPU by app via `container_cpu_usage_seconds_total`). |
| `infrastructure/terraform/provider.tf` | HCL | Terraform `>= 1.5.0`, `hashicorp/aws ~> 5.0`, default tags. |
| `infrastructure/terraform/variables.tf` | HCL | `aws_region=us-east-1`, `environment=dev`, `vpc_cidr=10.0.0.0/16`, `cluster_name`. |
| `infrastructure/terraform/main.tf` | HCL | Instantiates `networking` and `compute` modules. |
| `infrastructure/terraform/outputs.tf` | HCL | Outputs `vpc_id`, `security_group_id`. |
| `infrastructure/terraform/modules/networking/main.tf` | HCL | VPC, public subnet (`cidrsubnet`), IGW, route table + association. |
| `infrastructure/terraform/modules/networking/{variables,outputs}.tf` | HCL | Module I/O: `vpc_id`, `public_subnet_id`. |
| `infrastructure/terraform/modules/compute/main.tf` | HCL | Security group: ingress 80/443, egress all. |
| `infrastructure/terraform/modules/compute/{variables,outputs}.tf` | HCL | Module I/O: `security_group_id`. |

---

## Chapter 5: The Engineering & Debugging Incident Log (Case Studies)

### 5.1 Unpinned Trivy Action in CI

`a31516345ddbc727c078ad1ff0186976e1c9215f` — `fix(ci): replace unpinned trivy action with official container and add workflow_dispatch`

**Symptoms:** The `build.yml` scan step relied on a GitHub Action reference that was not pinned to a stable version, making the security-scan stage non-reproducible and fragile against upstream changes; the workflow also could not be re-run manually.

**Root Cause:** The Trivy scan was wired through an unpinned action reference rather than the official `aquasec/trivy` container image, and the workflow lacked a manual trigger.

**Engineering Fix:** The scan step was rewritten to run the official container directly (`docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:latest image --severity HIGH,CRITICAL --exit-code 0 --ignore-unfixed ...`) and `workflow_dispatch` was added to the `on:` block so the pipeline can be re-run on demand.

### 5.2 Broken `build.yml` and Missing Backend Dockerfile

`f3c8b24b0b818df6f0273c71adab47d2e8b384f7` — `fix(ci): resolve build.yml GitHub Actions errors and add backend Dockerfile`

**Symptoms:** The build workflow failed because there was no `backend/Dockerfile` to build, the image repository name was not OCI-compliant (uppercase), and the build context was wrong.

**Root Cause:** The control-plane container image had never been defined, the workflow used the raw `GITHUB_REPOSITORY` (which can contain uppercase), and the build context/Trivy pin were misconfigured.

**Engineering Fix:** Added `backend/Dockerfile` (multi-stage `python:3.12-slim`, non-root UID 10001, Uvicorn entrypoint) and `backend/app/main.py` with `/health` and `/metrics`; forced a lowercase repository name (`echo "lowercase=${GITHUB_REPOSITORY,,}"`), set `context: ./backend`, pinned Trivy, and added `backend/tests/test_api_health.py` + `httpx` to `requirements.txt`.

### 5.3 Completing the Kubernetes / Registry / Observability / IaC Layer

`3b4372f86fb5e442284333c908c8afe3959d3624` — `feat(infra): complete Person A deliverables for Kubernetes, Registry, Observability, CI/CD, Helm & IaC`

**Symptoms:** The engine could build and run containers locally, but there was no cluster integration, no image distribution, no dashboards, and no cloud IaC — the platform could not progress beyond single-host Docker.

**Root Cause:** The data-plane and distribution layers were unimplemented; the project needed `KubernetesService`, `ContainerRegistryService`, monitoring manifests, security manifests, Helm, Terraform, and CI workflows delivered together without conflicting with the engine work.

**Engineering Fix:** Implemented `registry.py` (OCI/GHCR auth, commit-SHA tagging, retry) and `kubernetes.py` (dynamic `Namespace/Secret/Deployment/Service/Ingress`); added Kind config + `setup-cluster.sh`, Prometheus/Grafana manifests + dashboard, `NetworkPolicy`/`ResourceQuota`, the three GitHub Actions workflows with Trivy, the Helm chart, Terraform AWS modules, and `test_kubernetes.py`/`test_registry.py` (reported 20/20 passing).

### 5.4 The Core Deployment Engine and Sample Applications

`e25c1c96ca8eba7077b7a00133c61b60bd1c7a41` — `feat: implement core deployment engine and sample applications (Phase 01)`

**Symptoms:** No working path existed from a repository to a running, health-checked container; the fundamental repository → build → container → URL loop had to be proven before any UI or cluster work.

**Root Cause:** Phase 01 required a complete engine: runtime auto-detection, secure Dockerfile generation, image builder, isolated runner, health checker, state-machine orchestrator, CLI, sample apps, tests, and project scaffolding.

**Engineering Fix:** Added the full `app/engine` package plus `examples/{python,node,dockerfile}-app`, a pytest unit + e2e suite, and `Makefile`/`.env.example`/`.gitignore`, establishing the deterministic state machine and the non-root/limited container envelope as the platform's baseline.

### 5.5 Zero-Conflict Two-Person Work Division

`8e0d5e4c1d0dbceeb8df015b4ccea93c24620e6b` — `docs: revamp README with complete architecture, status, and zero-conflict 2-person work division`

**Symptoms:** Parallel development of the engine (Person B) and the infrastructure/CI layer (Person A) risked merge conflicts and divergent architecture as both halves grew.

**Root Cause:** Without an explicit, documented split of responsibilities and a shared architecture reference, concurrent commits to overlapping files (README, Makefile, requirements) would collide.

**Engineering Fix:** The README was revamped to encode a "zero-conflict" division of labor and a canonical architecture/status view, giving both contributors a single source of truth and minimizing file-level contention (visible in the clean, additive commit history that follows).

---

## Chapter 6: Security, Privacy, Operations & Verification Deep-Dive

### 6.1 Security / Privacy / Threat Model

DeployHub executes untrusted user code, so isolation is layered:

- **Container boundary (Docker profile):** `--security-opt no-new-privileges`, `--memory 512m`, `--cpus=0.5`, `--pids-limit 256`, non-root UID `10001`, `capabilities.drop: ["ALL"]`, `allowPrivilegeEscalation: False`, host bind to `127.0.0.1` by default (`runner.py`, `config.py`).
- **Build hygiene:** generated `.dockerignore` excludes `.env`, `.git`, `.venv`, `node_modules`, and caches to avoid leaking secrets into layers (`templates.py`).
- **Kubernetes isolation:** per-app `Namespace` (`app-<name>`), `default-deny-and-isolate` `NetworkPolicy` (ingress only from `ingress-nginx`; egress limited to DNS + public internet with RFC1918 ranges excepted), and `app-tenant-quota` `ResourceQuota` (no LoadBalancer/NodePort, `pods: "10"`).
- **Registry privacy:** credentials are passed via `docker login --password-stdin` (never argv); when unset, pushes are skipped and images stay local (`registry.py`).
- **Documented guardrails (`docs/architecture.md` §9):** never mount `/var/run/docker.sock` into user containers, verify GitHub webhook signatures, never store secrets in Git/images/logs, rate-limit public endpoints, enforce per-user authorization.
- **Residual risks (qualitative):** `readOnlyRootFilesystem` is `False`; the Grafana admin password is `admin` in the dev manifest; the Terraform security group allows `0.0.0.0/0` on 80/443. These are dev-grade defaults to harden before production.

### 6.2 Observability / Logs

- **Engine logs:** `DeploymentResult.logs` accumulates timestamped `[HH:MM:SS] [STAGE] message` lines, streamed live by the CLI with ANSI colors (cyan in progress, green `RUNNING`, red `FAILED`).
- **Container/pod logs:** `runner.get_container_logs()` (`docker logs --tail`) and `kubernetes.get_pod_logs()` (`kubectl logs -l=app=... --all-containers`).
- **Metrics:** the API exposes Prometheus text at `/metrics` (`deployhub_up 1`); `prometheus.yaml` scrapes `deployhub-api.deployhub.svc.cluster.local:8000` and pods every 15s; Grafana (`grafana/grafana:10.3.3`) visualizes panels such as CPU by app via `container_cpu_usage_seconds_total`.
- **CI signal:** Trivy scans images for `HIGH,CRITICAL` (currently `--exit-code 0`, i.e., warn-only).

### 6.3 Performance Comparison Table

> **Disclaimer:** No benchmark harness or measured baselines exist in this repository. The table below is **qualitative**, derived from configured limits and architecture only. Numbers are configuration values, not measured throughput or latency.

| Dimension | Docker (local) | Kubernetes (Kind/EKS) | Notes |
| :--- | :--- | :--- | :--- |
| CPU limit | `0.5` (`--cpus=0.5`) | `500m` limit / `100m` request | Configured, not benchmarked |
| Memory limit | `512m` | `512Mi` limit / `128Mi` request | Configured, not benchmarked |
| Process limit | `256` (`--pids-limit`) | (namespace `ResourceQuota` pods=10) | Different isolation axes |
| Replicas | 1 container | `replicas` (default 1; Helm `replicaCount: 2`) | — |
| Update strategy | stop+remove (`docker rm -f`) | RollingUpdate `maxSurge:1 / maxUnavailable:0` | — |
| Health check | HTTP poll 1s interval, 120s timeout | liveness/readiness httpGet `/health` | — |
| Build timeout | `600s` (`DEFAULT_BUILD_TIMEOUT`) | same engine default | — |
| Image tag | `deployhub/<proj>:<sha7>` | `<registry>/<user>/<proj>:<sha7>` | Immutable commit-SHA tags |

### 6.4 Live Verification

Environment: `git 2.56.0`, `Python 3.14.8` (repo venv), `Docker 29.9.2`, Linux. Commands run from the repository root.

**`git describe --tags --always` → `a315163`** (no tags present; HEAD = `a31516345ddbc727c078ad1ff0186976e1c9215f`).

**Unit + manifest + API test suite (`test.yml` selection):**

```
$ PYTHONPATH=backend ./backend/.venv/bin/pytest -q \
    backend/tests/test_detector.py backend/tests/test_templates.py \
    backend/tests/test_registry.py backend/tests/test_kubernetes.py \
    backend/tests/test_api_health.py
...................                                                      [100%]
=============================== warnings summary ===============================
.../fastapi/testclient.py:1: StarletteDeprecationWarning: Using `httpx` with
  `starlette.testclient` is deprecated; install `httpx2` instead.
-- Docs: https://docs.pytest.org/en/stable/how-to/capture-warnings.html
19 passed, 1 warning in 0.64s
```

(The Docker-dependent `test_engine.py` e2e set is excluded here; the README badge cites 20/20 when it is included.)

**Engine CLI surface:**

```
$ PYTHONPATH=backend ./backend/.venv/bin/python -m app.engine.cli --help
usage: python -m app.engine.cli [-h] {deploy,stop,logs} ...
DeployHub Deployment Engine CLI
positional arguments:
  {deploy,stop,logs}
    deploy            Deploy a project repository
    stop              Stop a deployed container
    logs              Get logs of a container
```

**Repository scale:** 65 tracked files (excluding `.git`, the `.venv`, and `__pycache__`), confirming the compact, orchestration-focused footprint described throughout this document.