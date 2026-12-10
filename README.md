The lab utilizes a custom fork ([springboot-kafka-streams-microservices-demo](https://github.com/GiannisStathoudakis/springboot-kafka-streams-microservices-demo)) of [ZaTribune's Spring Boot Kafka Streams Demo](https://github.com/ZaTribune/springboot-kafka-streams-microservices-demo), which has been heavily modified and adapted to be natively compatible with this GitOps infrastructure project. 

It acts as a comprehensive e-commerce microservices application featuring multiple Java Spring Boot services, logical database-per-service MySQL isolation (utilizing Vault's dynamic credentials), and real-time event-driven streams powered by Redpanda.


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
        Vault["Vault"] --> ESO["ESO"] --> Apps["Spring Boot<br/>Distroless"]
        Apps --> MySQL[("MySQL<br/>OpenEBS")]
        Apps <--> RP["Redpanda<br/>Kafka API"]
    end

    ArgoCD -. Syncs .-> Cluster
    Envoy --> Apps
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

    Tempo -- Produce --> RP
    RP -- Consume --> Tempo

    LGTM --> Garage
    LGTM --> Grafana
    Mimir -. PromQL P95 .-> KEDA
```

## Infrastructure Stack

### Core Networking & Storage

| Component | Role |
| :--- | :--- |
| **Cilium** | CNI, Load Balancer, Hubble Observability, East-West routing (eBPF Kube-Proxy replacement), **WireGuard** transparent node-to-node encryption, and **eBPF Host Firewall** policies. |
| **Envoy Gateway** | North-South Traffic Management (Kubernetes Gateway API) with **Post-Quantum TLS (`X25519MLKEM768`)**, strict **TLS 1.3** enforcement, security headers, and namespace-scoped route attachment (`allowedRoutes` selector) to prevent route hijacking. |
| **OpenEBS (LVM)** | High-performance local persistent block storage (LVM LocalPV CSI) |
| **Garage** | Lightweight, S3-compatible object storage (Mimir, Loki, Tempo & Pyroscope backend) |
| **NodeLocal DNSCache (eBPF)** | Caches queries locally to eliminate CoreDNS latency. Uses **Cilium Local Redirect Policies (LRP)** for stateless, iptables-free traffic interception. |

### GitOps, Management & Security

| Component | Role |
| :--- | :--- |
| **ArgoCD** | GitOps Continuous Delivery (CD) engine |
| **Kargo** | GitOps Continuous Promotion & Lifecycle Orchestrator, templated via a reusable Helm chart (`Charts/kargo-pipeline`) with shared `PromotionTask`s and per-project values. |
| **Rancher** | Centralized Kubernetes management and cluster dashboard |
| **KEDA** | Kubernetes Event-driven Autoscaling. Dynamically scales microservice workloads (HPA) based on custom Prometheus (Mimir) telemetry queries. |
| **Vault** | Centralized Secret Management providing **dynamic, ephemeral database credentials** with least-privilege, per-service roles and policies. |
| **External Secrets (ESO)** | Namespace-scoped `SecretStore`s syncing isolated Vault secrets directly into Kubernetes-native secrets (zero cross-namespace secret leakage). |
| **Cert-Manager & Let's Encrypt** | Automated public TLS certificate provisioning (ECDSA P-256) |
| **Authentik** | Centralized Identity Provider (OIDC / SSO) |
| **Kyverno** | Kubernetes Policy Engine and Admission Controller |
| **Tetragon** | eBPF-based security observability and runtime enforcement |
| **Renovate** | Automated dependency and Helm chart version updates |
| **Network Policies & PSA** | Zero-Trust ingress/egress firewalls and Pod Security Admission enforcement *(see [`Policies/`](Policies/))* |

### Data & Messaging Middleware

| Component | Role |
| :--- | :--- |
| **Redpanda** | High-performance, C++ Kafka-compatible event streaming platform. Acts as the primary message broker for microservices **AND** serves as a resilient streaming buffer for high-throughput distributed trace ingestion (Tempo 3.x). |
| **MySQL** | Relational database storage layer enforcing **logical database-per-service isolation** (`orders_db`, `payment_db`, `stock_db`), each accessed via unique Vault-generated dynamic credentials. |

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

> **Lab Scope Note:** Designed to run the full distributed microservices topology within a 2-node local cluster (32 GB RAM). Stateful workloads (MySQL, Garage, Redpanda, LGTM) run with `replicas: 1`, Kargo runs a single POC stage, and Redpanda is shared between app messaging and Tempo's WAL—all of which would be separated and scaled for high availability in production.