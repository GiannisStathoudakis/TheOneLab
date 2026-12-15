Security policies for the cluster, split by layer (host, network, admission, and runtime).

## Structure

- **`/Cilium`**
  - **Host Firewall (`node-security-policy.yaml`):** Replaces UFW (disabled during VM provisioning) with a `CiliumClusterwideNetworkPolicy` on Linux nodes.
    - Exposes only `80`/`443` publicly and SSH (`22`) from the management subnet (`10.17.3.0/24`).
    - Keeps control-plane and overlay ports (`6443`, `9345`, `10250`, `4240`, `4244`, `8472`, `51871`) restricted to `host` and `remote-node`.
    - Limits pod-to-host (`cluster`) traffic strictly to the Kubernetes API (`6443`).
    - Allows `rke2-metrics-server` (`10250`) and `hubble-relay` (`4244`) via scoped `fromEndpoints` rules.
  - **Namespace Micro-segmentation (`ecommerce-zero-trust.yaml`):** Default-deny ingress and egress for `ecommerce`. Allows inbound `9091` only from Envoy Gateway and intra-namespace traffic between microservices. Outbound is restricted to CoreDNS/NodeLocal DNSCache (via Cilium LRP), MySQL, Redpanda, Alloy, Pyroscope, intra-namespace services, and L7 `toFQDNs` HTTPS rules for approved external domains.
  - **Runtime Policies (`Tetragon`):** Uses `security_bprm_check` kprobes via `TracingPolicyNamespaced`:
    - `tetragon-block-memory-exec.yaml` (`ecommerce`): Kills (`SIGKILL`) execution from `/memfd:`, `/tmp/`, and `/dev/shm/`.
    - `tetragon-block-enumeration.yaml` & `tetragon-block-suspicious-tools.yaml` (`loki`): Kills recon tools (`whoami`, `id`, `ip`, `uname`), `sudo`, package managers, and reverse-shell binaries (`nc`, `ncat`, `socat`). `curl` and `wget` stay in audit mode so init containers don't break.

- **`/Kubernetes`**
  - `spring-apps-namespace.yaml` & `limit-resource.yaml`: Enforces the `restricted` Pod Security Standard and sets default `LimitRange` values for `ecommerce`.

- **`/Kyverno`**
  - `disallow-latest-tag.yaml`: `ValidatingPolicy` (CEL) that rejects `:latest` and untagged images across all container types at admission.