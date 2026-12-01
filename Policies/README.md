This directory defines the baseline security guardrails for the cluster, applying a **Defense in Depth** approach across the Host, Network, Admission, and Kernel Runtime layers rather than relying on a single perimeter.

## Architecture Structure

- **`/cilium`**:
  - **Host Firewall (`CiliumClusterwideNetworkPolicy`):** Replaces traditional OS-level firewalling (UFW, explicitly disabled during VM provisioning) with declarative, GitOps-managed eBPF host policies. Restricts node-level ingress on Linux hosts, isolating control-plane and internal cluster ports (`6443`, `9345`, `10250`, WireGuard, and host-networked Alloy OTLP endpoints) to internal cluster/node entities while exposing only public HTTP/HTTPS (`80`/`443`) and management SSH.
  - **eBPF Runtime Enforcement (`Tetragon`):** Uses kernel-level `sys_execve` kprobes to terminate (`SIGKILL`) interactive reverse shells and enumeration/reconnaissance binaries across standard workloads. Hardened Distroless namespaces (`ecommerce`) are excluded from standard binary blocks to preserve ephemeral container debugging (`kubectl debug`), while remaining protected by `block-memory-exec` against fileless execution from RAM (`/memfd:`) or writable `/tmp` directories.
- **`/kubernetes`**:
  - **Pod Security Standards & Resource Guardrails:** Enforces the `restricted` Pod Security Admission profile (blocking root execution, privilege escalation, and unsafe capabilities) alongside namespace `LimitRange` defaults on `ecommerce`.
  - **Network Micro-segmentation (`NetworkPolicy`):** Isolates workload ingress so application ports (`8080`, `9091`) only accept traffic from Envoy Gateway, Grafana Alloy, and intra-namespace services.
- **`/kyverno`**:
  - **Admission Control (`ClusterPolicy`):** Blocks mutable `:latest` container image tags at admission time to enforce immutable, digest/SHA-pinned GitOps deployments.