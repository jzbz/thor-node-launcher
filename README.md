Helm Charts

========

Charts to deploy THORNode stack and tools.
It is recommended to use the Makefile commands available in this repo
to start the charts with predefined configuration for most environments.

Once you have your THORNode up and running, please follow instructions [here](https://gitlab.com/thorchain/thornode) for the next steps.

> **Security notice — CVE-2026-98432 (Linux kernel, remote root):** every Kubernetes node needs a patched kernel and a reboot.
> See [docs/CVE-2026-98432.md](./docs/CVE-2026-98432.md).

> **Security advisory — RSA-2048 (unconfirmed rumor):** run `make rsa-check` and work through
> [docs/RSA-2048-Advisory.md](./docs/RSA-2048-Advisory.md).

## Requirements

- Running Kubernetes cluster
- Kubectl configured, ready and connected to running cluster
- Helm 3 (version >=3.2, can be installed using make command below)

## Running Kubernetes cluster

To get a Kubernetes cluster running, you can use the Terraform scripts [here](https://gitlab.com/thorchain/devops/cluster-launcher).

## Install Helm 3

Install Helm 3 if not already available on your current machine:

```bash
make helm
```

## Install Helm plugins

Install Helm plugins needed to run all the next commands properly. This includes a "diff" plugin
used to display changes between deployments.

```bash
make helm-plugins
```

## Deploy tools

To deploy all tools needed, metrics, logs management, run the command below.
This will run commands: install-prometheus, install-loki, install-metrics.

```bash
make tools
```

To destroy all those resources run the command below.

```bash
make destroy-tools
```

You can install those tools separately using the sections below.

## Deploy THORNode

It is important to deploy the tools first before deploying the THORNode services as
some services will have metrics configuration that would fail and stop the THORNode deployment.

The commands deploy the umbrella chart `thornode-stack` in the background in the Kubernetes
namespace `thornode`.

```bash
make install
```

## Local values

To change a Helm value for your own node, don't edit the values files in this repository:
`make update` pulls the repository first, and a local edit to a tracked file blocks that pull
as soon as a release changes the same file. Put your overrides in a local values file next to
the tracked one. Local values files are ignored by git, are left alone by `make pull` and
`make update`, and are passed to Helm after the tracked file, so they override it. Only the
commands in this table take a local values file:

| Command                       | Tracked values file                     | Local values file                                   |
| ----------------------------- | --------------------------------------- | --------------------------------------------------- |
| `make install`, `make update` | `thornode-stack/<net>.yaml`             | `thornode-stack/<net>.local.yaml`                   |
| `make install-loki`           | `loki/values.yaml`, `alloy/values.yaml` | `loki/values.local.yaml`, `alloy/values.local.yaml` |
| `make install-prometheus`     | `prometheus/values.yaml`                | `prometheus/values.local.yaml`                      |

`<net>` is `mainnet`, `stagenet` or `chainnet`. For example, `thornode-stack/mainnet.local.yaml`
for a node that uses an external Bitcoin RPC instead of the bundled daemon:

```yaml
bitcoin-daemon:
  enabled: false
thornode:
  bifrost:
    env:
      BIFROST_CHAINS_BTC_RPC_HOST: https://rpc.example.com/btc
```

A command that finds a local values file prints `=> Applying local values from <file>`, and
the Helm diff it shows before the confirmation prompt includes the file's effect.

- Helm merges maps key by key and replaces lists as a whole. Don't copy `thornode.versions`
  into a local values file: your node would stay on the images listed there and stop
  following new releases.
- Set a key to `null` to remove a default.
- Values the scripts pass with `--set` win over every values file, so a local values file
  can't change them. For example: `global.net`, `global.mnemonicSecret`,
  `global.passwordSecret`, `thornode.type`, `thornode.persistence.storageClassDefault`, and
  the component switches that `make install` sets for the `fullnode` and `daemons` node types.
  `thornode-stack/mainnet.yaml` also sets `thornode.signer.mnemonicSecret`. The chart uses it
  only when `global.mnemonicSecret` is not set, so it has no effect under `make install`.
- Don't put chain RPC credentials in a local values file. Bifrost takes those from the
  `bifrost` secret, see `secretEnv` in [thornode/values.yaml](./thornode/values.yaml).
- For `make install` and `make update`, a values file passed as `EXTRA_ARGS="-f <file>"` is
  applied after the local values file.
- `make set-monitoring` writes its alertmanager configuration to `prometheus/values.local.yaml`,
  and stops if that file already sets `alertmanager`.

## THORNode commands

The Makefile provide different commands to help you operate your THORNode.

# help

To get information and description about all the commands available through this Makefile.

```bash
make help
```

# status

To get information about your node on how to connect to services or its IP, run the command below.
You will also get your node address and the vault address where you will need to send your bond.

```bash
make status
```

# shell

Opens a shell into your `thornode` deployment service selected:

```bash
make shell
```

# restart

Restart a THORNode deployment service selected:

```bash
make restart
```

# logs

Display stream of logs of a THORNode deployment selected:

```bash
make logs
```

# set-node-keys

Send a `set-node-keys` to your node, which will set your node keys automatically for you
by retrieving them directly from the `thornode` deployment.

```bash
make set-node-keys
```

# set-ip-address

Send a `set-ip-address` to your node, which will set your node ip address automatically for you
by retrieving the load balancer deployed directly.

```bash
make set-ip-address
```

# set-version

Send a `set-version` to your node, which will set your node version according to the
docker image you last deployed.

```bash
make set-version
```

# pause

Send a `pause-chain` to your node, which will globally halt THORChain for 300 blocks. This is only to be used by node operators in the event of an emergency, such as a suspected attack on the network. This can only be done once by each node operator per churn. Nodes found abusing this command may be banned by other node operators. Use with extreme caution!

```bash
make pause
```

# resume

Send a `resume-chain` to your node, which will unpause the network if it is currently paused.

```bash
make resume
```

# relay

Send a message on behalf of your node that will be relayed to a public channel on the dev Discord. This may be used for a number of purposes, including:

- publicly state approval or disapproval for a proposal
- propose to ban bad nodes
- alert the community to something suspicious
- share logs via pastebin
- explain the reason for `pause` / `resume` the network
- etc.

Please do not spam the Discord channels. Attempts to collude or otherwise abuse this privelege may lead to revocation of this feature.

```bash
make relay
```

## Attaching files for the devs

`make relay` can attach up to 5 files (logs, heap profiles, configs) instead of
a pastebin link. Requires [age](https://github.com/FiloSottile/age#installation).

Attachments are enabled once the devs' age keys are published in
`scripts/relay-recipients.txt`. Until then `make relay` sends text only and
does not ask for files.

- Each file is encrypted on your machine to the dev keys pinned in
  `scripts/relay-recipients.txt`, then posted as a reply to your message. Only
  the devs can decrypt it; the relay bot, Discord and other readers see
  ciphertext.
- The message is signed with your node key and lists each encrypted file's
  sha256 and size. The relay checks the signature, so the devs know which node
  sent the files, and accepts only uploads that match the signed list. The devs
  see the relay's post, not the signed message, so this check relies on the
  relay itself being trustworthy.
- The channel is public: everyone sees your node, the message text, and each
  file's name and size. Rename files whose names say too much.
- Files are limited to 8 MiB each after encryption: compress large logs first.
  Posts and attachments are deleted after a week.
- Check files for secrets before sending, e.g. chain RPC URLs that carry an API
  token.

```bash
make relay
# or non-interactively choose the files:
RELAY_FILES="bifrost.log thornode-heap.pb.gz" make relay
```

File paths are relative to the node-launcher directory (`~` works) and are
separated by spaces, so a path can't contain one: rename or copy such a file
first. A failed upload is retried twice. The relay is the pod's `THOR_NODE_RELAY_URL` if set in
the thornode `env:` values, else the default; set `NODE_RELAY_URL` to override
both the message and the uploads.

## Destroy THORNode

To fully destroy the running node and all services, run that command:

```bash
make destroy
```

## Deploy metrics management Prometheus / Grafana stack

It is recommended to deploy a Prometheus stack to monitor your cluster
and your running services.

The metrics management is split across 2 commands: install-prometheus, install-metrics.

You can deploy the metrics management automatically using the command below:

```bash
make install-prometheus install-metrics
```

This command will deploy the prometheus chart and the metrics server files.
It can take a while to deploy all the services, usually up to 5 minutes
depending on resources running your kubernetes cluster.

You can check the services being deployed in your kubernetes namespace `prometheus-system`.

### Access Grafana

We have created a make command to automate this task to access Grafana from your
local workstation:

```bash
make grafana
```

Open http://localhost:3000 in your browser.

Login as the `admin` user. The default password should have been displayed in the previous command (`make grafana`).

To access Grafana from a remote machine, you need to modify the grafana port-forward command to allow remote connection by adding
the option `--address 0.0.0.0` at the end of the command like this:

```bash
@kubectl -n prometheus-system port-forward service/prometheus-grafana 3000:80 --address 0.0.0.0
```

### Access Prometheus admin UI

We have created a make command to automate this task to access Prometheus from your
local workstation:

```bash
make prometheus
```

Open http://localhost:9090 in your browser.

### Configure alert manager within Prometheus

Full documentation can be found here https://prometheus.io/docs/alerting/latest/configuration.
You can see an example of a slack configuration and adding prometheus rules in the file `prometheus/values.yaml`.

Once you have updated the configuration, you can update your current metrics deployment
by running the install command again:

```bash
make install-prometheus
```

You can access the alert-manager administration dashboard by running the command below:

```bash
make alert-manager
```

This dashboard will allow you to "silence" alerts for a specific period of time.

### Destroy metrics management stack

```bash
make destroy-prometheus destroy-metrics
```

## Deploy Loki logs management stack

It is recommended to deploy a logs management ingestor stack within Kubernetes to redirect all logs
within a database to keep history over time as Kubernetes automatically rotates logs after a while
to avoid filling the disks.
The default stack used within this repository is Loki, created by Grafana and open source.
To access the logs you can then use the Grafana admin interface that was deployed through the Prometheus command.

You can deploy the log management automatically using the command below:

```bash
make install-loki
```

This command will deploy the Loki chart.
It can take a while to deploy all the services, usually up to 5 minutes
depending on resources running your kubernetes cluster.

You can check the services being deployed in your kubernetes namespace `loki-system`.

### Access Grafana

See previous section to access the Grafana admin interface through the command `make grafana`.

### Browse Logs

Within the Grafana admin interface, to access the logs, find the `Explore` view from the left menu sidebar.
Once in the `Explore` view, select Loki as the source, then select the service you want to show the logs by creating a query.
The easiest way is to open the "Log browser" menu, then select the "job" label and then as value, select the service you want.
For example you can select `thornode/bifrost` to show the logs of the Bifrost service within the default `thornode` namespace
when deploying a mainnet validator THORNode.

### Destroy Loki logs management stack

```bash
make destroy-loki
```

### Alerts

A guide for setting up Prometheus alerts can be found in [Alerting.md](./docs/Alerting.md)

## Charts available:

### THORNode full stack umbrella chart

- thornode-stack: Umbrella chart packaging all services needed to run
  a fullnode or validator THORNode.

This should be the only chart used to run THORNode stack unless
you know what you are doing and want to run each chart separately (not recommended).

### THORNode services:

- thornode: THORNode daemon & API
- gateway: Gateway proxy to get a single IP address for multiple deployments
- bifrost: Bifrost service
- midgard: Midgard API service

### Inbound networking

The `gateway` chart provides a single public IP for inbound P2P. Alternatively, front
the node with your own proxy (e.g. a VPS) and set the advertised IP with
`global.externalIP` — either disable the `gateway` and DNAT to the node's NodePorts
(pin them with `service.nodePort`), or keep the `gateway` for API-surface restriction
and rate-limit at the proxy edge. See
[Bring-Your-Own-Proxy.md](./docs/Bring-Your-Own-Proxy.md). `global.externalIP` is
required whenever the advertised Service is `NodePort`: there is no NodePort IP
detection. Without it an empty IP is written, or ip-init fails if the ConfigMap
already holds a non-empty IP (it never blanks one).

### Optional services

- erpc: eRPC caching proxy for bifrost's BASE scanner, off by default. See [erpc/README.md](./erpc/README.md).

### External services:

- \*-daemon: Individual chain fullnode daemons

### Tools

- prometheus: Prometheus stack for metrics
- loki: Loki stack for logs

### Development

The image used for CI of this repository is found in [ci/](./ci/).

The node daemon images used in the charts here are built from [ci/images/](./ci/images).

## Troubleshooting

1. Patch failed on forbidden field during `make install` or `make update`.

```
Error: UPGRADE FAILED: cannot patch "midgard-timescaledb" with kind StatefulSet: StatefulSet.apps "midgard-timescaledb" is invalid: spec: Forbidden: updates to statefulset spec for fields other than 'replicas', 'template', and 'updateStrategy' are forbidden
```

This is caused when the chart contains a change on a field that cannot be patched. Typically this occurs on volume size changes for the PVC template in a StatefulSet. In order to proceed you must simply delete the existing StatefulSet before re-running `make install` or `make update` - adding `--cascade=orphan` if you do not wish to disrupt the currently running pods:

```bash
kubectl -n <name> delete statefulsets.apps midgard-timescaledb --cascade=orphan
```

In most cases the change comes from a default that was updated for good reason and this change should be applied to the existing PVC. If your Kubernetes infrastructure supports resizeable volumes, you can simply edit the existing PVC to the updated size from the original diff output - for example:

```bash
kubectl -n <name> get pvc                              # show current
kubectl -n <name> edit pvc data-midgard-timescaledb-0  # edit spec.resources.requests.storage with the new value
```

If your Kubernetes infrastructure does not support resizeable volumes, after installing or updating you can recreate it by scaling down, deleting the PVC, then scaling back up - for example:

```bash
kubectl -n <name> scale statefulset midgard-timescaledb --replicas 0
kubectl -n <name> delete pvc data-midgard-timescaledb-0
kubectl -n <name> scale statefulset midgard-timescaledb --replicas 1
```
