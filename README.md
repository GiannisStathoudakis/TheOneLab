The lab utilizes a custom fork ([springboot-kafka-streams-microservices-demo](https://github.com/GiannisStathoudakis/springboot-kafka-streams-microservices-demo)) of [ZaTribune's Spring Boot Kafka Streams Demo](https://github.com/ZaTribune/springboot-kafka-streams-microservices-demo), which has been heavily modified and adapted to be natively compatible with this GitOps infrastructure project. 

It acts as a comprehensive e-commerce microservices application featuring multiple Java Spring Boot services, logical database-per-service MySQL isolation (utilizing Vault's dynamic credentials), and real-time event-driven streams powered by Redpanda over TLS and SCRAM-SHA-256.


## System Architecture

### 1. GitOps Delivery & Application Runtime

```mermaid
flowchart LR
    subgraph CI["DevSecOps Supply Chain"]
        GHA["GitHub Actions<br/>SAST / Trivy"] --> GHCR[("GHCR")] --> Kargo["Kargo"] --> ArgoCD["ArgoCD"]
    end

    subgraph Edge["Ingress & Auth"]
        Users(["Users"]) --> Envoy["Envoy Gateway API<br/>PQ TLS 1.3"]
        Envoy -. OIDC .-> Authentik["Authentik"]
    end

    subgraph Cluster["RKE2 Cluster (Cilium eBPF / WireGuard / NodeLocal DNS / Kyverno)"]
        Vault["Vault<br/>TLS Hot-Reload"] --> ESO["ESO"] --> Apps["Spring Boot<br/>Distroless"]
        Apps -- TLS 1.3 --> MySQL[("MySQL<br/>OpenEBS")]
        Apps <-- SASL_SSL / SCRAM --> RP["Redpanda<br/>Kafka API"]
        PG[("CloudNativePG<br/>OpenEBS")]
    end

    ArgoCD -. Syncs .-> Cluster
    Envoy --> Apps
    Authentik -- TLS 1.3 --> PG
```

### 2. Unified Observability Pipeline

```mermaid
flowchart LR
    subgraph Sources["Telemetry"]
        Apps["Spring Boot<br/>OTel Agent"]
        Tetragon["Tetragon<br/>eBPF IPS"]
    end

    Alloy["Grafana Alloy"]

    subgraph LGTM["Observability"]
        Loki["Loki"]
        Mimir["Mimir"]
        Tempo["Tempo"]
        Pyroscope["Pyroscope"]
    end

    RP["Redpanda<br/>Kafka WAL"]
    Garage[("Garage S3")]
    Grafana["Grafana UI"]
    KEDA["KEDA<br/>Autoscaler"]

    Apps -- OTLP --> Alloy
    Apps -- JFR Profiles --> Pyroscope
    Tetragon -- Events --> Alloy

    Alloy -- Logs --> Loki
    Alloy -- Metrics --> Mimir
    Alloy -- Traces --> Tempo

    Tempo -- Produce (SASL_SSL) --> RP
    RP -- Consume (SASL_SSL) --> Tempo

    LGTM --> Garage
    LGTM --> Grafana
    Mimir -. PromQL P95 .-> KEDA
```

## Infrastructure Stack

### Core Networking & Storage

| Component | Role |
| :--- | :--- |
| **Cilium** | eBPF CNI (kube-proxy replacement), Load Balancer, East-West routing, and network security enforcement. |
| **Envoy Gateway** | North-South ingress controller based on Kubernetes Gateway API. |
| **OpenEBS (LVM)** | Local persistent block storage (LVM LocalPV CSI). |
| **Garage** | Lightweight, S3-compatible object storage (LGTM backend). |
| **NodeLocal DNSCache (eBPF)** | Local DNS caching via Cilium Local Redirect Policies (LRP) for stateless, iptables-free interception. |

### GitOps, Management & Security

| Component | Role |
| :--- | :--- |
| **ArgoCD** | GitOps Continuous Delivery (CD) engine. |
| **Kargo** | GitOps Continuous Promotion & Lifecycle Orchestrator via a reusable Helm chart (`Charts/kargo-pipeline`). |
| **KEDA** | Event-driven autoscaling (HPA) powered by custom PromQL queries against Mimir. |
| **Vault** | Centralized secrets management and dynamic database credential engine. |
| **External Secrets (ESO)** | Syncs Vault secrets into Kubernetes-native secrets per namespace. |
| **Cert-Manager & Trust-Manager** | Public TLS (Let's Encrypt), Internal PKI lifecycle, and cluster-wide CA/JKS distribution. |
| **Authentik** | Centralized Identity Provider (OIDC / SSO). |
| **Kyverno** | Kubernetes policy engine and admission controller. |
| **Tetragon** | eBPF-based runtime security observability and enforcement. |
| **Network Policies & PSA** | Default-deny namespace isolation and Pod Security Admission *(see [`Policies/`](Policies/))*. |

### Data & Messaging Middleware

| Component | Role |
| :--- | :--- |
| **Redpanda** | Kafka-compatible event streaming platform serving both microservice messaging and Tempo 3.x's distributed trace WAL. |
| **MySQL** | Relational database layer with logical database-per-service isolation (`orders_db`, `payment_db`, `stock_db`). |
| **CloudNativePG** | Operator-managed PostgreSQL cluster backing platform services with logical database isolation (`authentik_db`). |

### Observability Stack

| Component | Role |
| :--- | :--- |
| **Grafana** | Unified dashboard visualization and APM UI |
| **Grafana Alloy** | Primary telemetry pipeline acting as a **Unified Agent**. It ingests all application telemetry (**logs, metrics and traces**) natively via OTLP directly from the Spring Boot OpenTelemetry Agents. It features **Multi-Tenancy Routing** and **Embedded Host Metrics**, dynamically splitting telemetry into distinct `app` and `infra` tenants at the edge and using OTel filter processors to drop high-cardinality noise (e.g., `/actuator/health`, `/health`, and `/ready` traces) before routing them to the decoupled backends. |
| **Grafana Mimir (Distributed)** | Horizontally scalable time-series metrics database deployed in microservices topology (isolating Read/Write paths). *(Cost-optimized: S3-backed storage with Memcached acceleration)* |
| **Loki (SimpleScalable)** | Log aggregation and querying. Decouples ingestion from querying to prevent heavy searches from impacting log writes. *(Cost-optimized: S3-backed storage with dynamic stream-level retention)* |
| **Tempo (Distributed)** | Scalable tracing backend utilizing Tempo 3.x's event-driven architecture—buffering ingested traces through **Redpanda (Kafka WAL)** between Distributors and Block-Builders / Live-Stores (replacing traditional Ingesters). Includes an active Metrics-Generator for RED metrics. *(Cost-optimized: S3-backed with strict 7-day retention)* |
| **Pyroscope** | Continuous application profiling backend. It ingests JFR profiles directly from the Spring Boot applications. *(Cost-optimized: S3-backed with strict 7-day retention)* |
| **Hubble** | Network and service communication flow observability (via Cilium) |

---

## CI/CD & DevSecOps Pipeline

> **Implementation Note:** The application build definitions, container hardening, and packaging logic are maintained inside the application source repository: **[`springboot-kafka-streams-microservices-demo`](https://github.com/GiannisStathoudakis/springboot-kafka-streams-microservices-demo)**.
> - **GitHub Actions CI:** [`.github/workflows/`](https://github.com/GiannisStathoudakis/springboot-kafka-streams-microservices-demo/tree/master/.github/workflows) 
> - **Hardened Distroless Dockerfile:** [`Dockerfile`](https://github.com/GiannisStathoudakis/springboot-kafka-streams-microservices-demo/blob/master/ms-orders/Dockerfile) 
> - **Helm Packaging & Charts:** [`chart/`](https://github.com/GiannisStathoudakis/springboot-kafka-streams-microservices-demo/tree/master/chart)

To ensure secure, automated, and reproducible delivery, the microservices utilize a streamlined **DevSecOps** pipeline powered by **GitHub Actions** and **Helm**:

- **Pre-Build Security Scans:** Source code is actively scanned for hardcoded secrets using **GitLeaks** and statically analyzed for vulnerabilities (SAST) using **Semgrep**.
- **Build & Distroless Containerization:** Java applications are built via Maven in the CI pipeline and packaged into minimal **Distroless JRE** container images using Docker Buildx. By eliminating the OS shell (`sh`/`bash`) and package managers, we achieve a hardened runtime with a drastically reduced attack surface, faster cold starts, and minimal resource consumption. 
  *(Note: Because distroless images lack a shell, emergency in-pod troubleshooting is strictly handled via Kubernetes Ephemeral Containers using `kubectl debug`.)*
- **Post-Build Vulnerability Scanning:** Before distribution, **Trivy** scans container images for OS and library-level CVEs.
- **Image Registry & Provenance:** Production-ready container images are pushed to the **GitHub Container Registry (GHCR)** alongside generated Software Bill of Materials (SBOMs).
- **Helm Chart Delivery:** Application workloads are packaged into standardized **Helm Charts**, allowing declarative GitOps deployments seamlessly managed by ArgoCD and promoted by Kargo.

## Security Architecture (Defense-in-Depth)

Security is enforced across every layer of the stack rather than relying solely on perimeter controls:

- **Edge & Transport Security:** North-South traffic is terminated at Envoy Gateway with strict **TLS 1.3** and **Post-Quantum Key Exchange (`X25519MLKEM768`)**, fronted by **Authentik OIDC** authentication and namespace-scoped route attachment (`allowedRoutes`).
- **Network & Kernel Isolation:** **Cilium eBPF** enforces transparent **WireGuard** node-to-node encryption, **eBPF Host Firewall** rules, and default-deny Zero-Trust `CiliumNetworkPolicy` boundaries per namespace.
- **Internal PKI & End-to-End TLS:** An automated internal CA (`cert-manager` + `trust-manager`) issues ECDSA P-256 certificates for Vault, MySQL, CloudNativePG, and Redpanda. MySQL enforces `--require-secure-transport=ON` (TLS 1.3 / `VERIFY_IDENTITY`), CloudNativePG enforces `hostssl`-only TLS 1.3 (`verify-full`) with native certificate hot-reload, and Redpanda enforces `SASL_SSL` across its Kafka and Admin APIs—verified via Trust-Manager-generated JKS/PEM truststores inside shell-less Distroless Java containers and Tempo.
- **Zero Static Credentials & Scoped Access:** Vault generates ephemeral, least-privilege **MySQL & PostgreSQL** credentials (14h TTL, namespace-isolated via Vault identity templating) over encrypted connections with automated rolling reloads via **Stakater Reloader**, and stores isolated **SCRAM-SHA-256** credentials per Kafka client backed by scoped Redpanda topic/group ACLs. All secrets are synced via namespace-scoped **External Secrets (`SecretStore`)**, while Vault hot-reloads its own TLS certs via `SIGHUP` without resealing.
- **Runtime Hardening & eBPF IPS:** Application pods run as non-root **Distroless JRE** containers with `readOnlyRootFilesystem`, all Linux capabilities dropped, `automountServiceAccountToken: false`, and `-XX:+DisableAttachMechanism`. **Kyverno** enforces admission policies while **Tetragon** blocks fileless/memory execution (`SIGKILL`) at the kernel level, shipping security events to Loki with 1-year retention.

> **Lab Scope Note:** Designed to run the full distributed microservices topology within a 2-node local cluster (32 GB RAM). Stateful workloads (MySQL, CloudNativePG, Garage, Redpanda, LGTM) run with `replicas: 1`, Kargo runs a single POC stage, and Redpanda is shared between app messaging and Tempo's WAL—all of which would be separated and scaled for high availability in production.
