# Management servers

`clusterSize.numMgmds` sets the number of management servers (MGMd): 1 (default) or 2.

```yaml
clusterSize:
  numMgmds: 2
```

| Pod | Node id | Entrypoint |
|---|---|---|
| `mgmds-0` | 65 | `files/scripts/mgmds.sh` with one, `files/scripts/mgmds_ha.sh` with two |
| `mgmds-1` | 66 | `files/scripts/mgmds_ha.sh` |

With `isMultiNodeCluster: true` the two never share a Kubernetes node, and a data node never shares one with either. Two management servers and two data nodes therefore need four schedulable nodes.

## How clients find them

- Data nodes and MySQL servers get a connect string naming both pods.
- Scripts that wait for a management server, and the REST server, use the headless Service `headless-mgmds-ready`, which resolves to the Ready ones only. The REST server cannot take a list: `rdrs2` rejects a configuration with more than one management server.
- `headless-mgmds` publishes addresses before the pods are Ready, because the two have to reach each other to start.

## Start

The configuration database is not persisted, so every start is an initial start.

1. **The other one is running:** the pod activates its own node id through it, starts from the configuration it serves, then sends `reload config` so that this pod's `config.ini` takes effect on both. It cannot start from `config.ini` directly: `ndb_mgmd` refuses a file that differs from what its peer serves, and the two differ while a data node is deactivated.
2. **The other one is not running, or does not list this node id:** the pod starts from `config.ini` with `--nowait-nodes`. This covers a new cluster and an upgrade from one management server to two.

A pod is Ready once its own `config.ini` is in effect.

A management server that joins a cluster with started data nodes keeps its client port closed until it becomes arbitrator or `ArbitrationRankWait` (60 s) passes. The other one stays arbitrator, so a restart takes a little over a minute. The startup probe allows three minutes.

## Stop

- **Planned stop** (upgrade, drain, pod deletion): the pod deactivates its node id through the other management server, which then stops it. The cluster can change its configuration while the pod is away.
- **Abrupt loss:** the other management server becomes arbitrator, and the data nodes, MySQL servers and REST servers keep running. The lost node id is still active, so configuration changes are refused until its pod is back. Activating and deactivating a data node are configuration changes, so do not restart data nodes in that window.

## Changing the number

Changing `numMgmds` changes `config.ini` and the connect strings, which restarts every RonDB pod. The pre-upgrade hook rolls the management servers first. Two of them take about three minutes, inside the hook's default `mgmdPreUpgradeRolloutTimeout` of 5 minutes; give `helm upgrade` a `--timeout` of 15 minutes or more.

If a management server pod never becomes Ready, a corrected upgrade does not replace it: a StatefulSet rolling update waits for the broken pod first. Delete the pod, and it is recreated from the new template.
