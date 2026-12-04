# Galera Cluster with MariaDB

This document provides detailed instructions and best practices for deploying and managing a MariaDB Galera Cluster using the Helm chart available in this repository. Galera Cluster is a synchronous multi-master replication solution for MariaDB, providing high availability and scalability.

```mermaid
architecture-beta
    group api[MariaDB Galera Cluster Statefulset]

    service db1(database)[Node1] in api
    service db2(database)[Node2] in api
    service db3(database)[Node3] in api

    service gateway(internet)[Service Loadbalancer]
    service app(internet)[Application]

    junction junctionCenter in api
    junction junctionRight in api
    junction junctionLeft in api

    db1:T -- B:junctionRight
    db2:T -- B:junctionCenter
    db3:T -- B:junctionLeft

    junctionRight:L -- R:junctionCenter
    junctionLeft:R -- L:junctionCenter
    junctionCenter:T -- B:gateway
    gateway:T -- B:app
```



### Galera Cluster Setup

#### Basic Galera Cluster

Deploy a 3-node Galera cluster with automatic bootstrap:

```yaml
galera:
  enabled: true
  name: "mycluster"
  replicaCount: 3
  bootstrap:
    enabled: true

auth:
  rootPassword: "mySecurePassword"
  database: "mydatabase"
  username: "myuser"
  password: "myUserPassword"
```

#### Production Galera Setup

```yaml
galera:
  enabled: true
  name: "production-cluster"
  replicaCount: 3
  wsrepSlaveThreads: 4
  sst:
    user: "sstuser"
    password: "secureSST_Password"
  innodb:
    flushLogAtTrxCommit: 2
    bufferPoolSize: "2G"

auth:
  rootPassword: "verySecureRootPassword"
  database: "production_db"
  username: "app_user"
  password: "secureUserPassword"

# Pod anti-affinity for spreading nodes across different hosts
affinity:
  podAntiAffinity:
    preferredDuringSchedulingIgnoredDuringExecution:
    - weight: 100
      podAffinityTerm:
        labelSelector:
          matchLabels:
            app.kubernetes.io/name: mariadb
        topologyKey: kubernetes.io/hostname
```

#### Galera with Existing SST Secret

```yaml
galera:
  enabled: true
  name: "secure-cluster"
  replicaCount: 3
  sst:
    existingSecret: "galera-sst-credentials"
    secretKeys:
      userKey: "sst-user"
      passwordKey: "sst-password"

# Create the secret separately:
# kubectl create secret generic galera-sst-credentials \
#   --from-literal=sst-user=sstuser \
#   --from-literal=sst-password=your-secure-password
```

#### Parallel Start and Bootstrap Election (recommended)

With the default `galera.podManagementPolicy: OrderedReady`, the StatefulSet starts the pods one by one and a node
bootstraps the cluster when its datadir is empty and it is replica 0, when its `grastate.dat` has
`safe_to_bootstrap: 1`, or when `galera.forceSafeToBootstrap` is set. The bootstrapping node's data becomes the
cluster's data, and the other nodes copy it by state snapshot transfer (SST). So after a full stop, a node that comes
back with old or no data can bootstrap and overwrite the newer data of the other nodes:

- replica 0 with an empty datadir (lost or recreated PVC) bootstraps an empty cluster;
- replica 0 with stale data (a volume restored from an old snapshot, a disk that silently stopped receiving writes)
  bootstraps and rolls the cluster back to that state;
- two nodes with `safe_to_bootstrap: 1` form two separate clusters.

Setting `galera.podManagementPolicy: Parallel` starts every pod at once and elects the node that bootstraps by its
data:

- if a node of the cluster answers on the Galera port (4567), a starting node joins it;
- otherwise every node publishes its Galera position (`<uuid>:<seqno>` from `grastate.dat`, recovered from InnoDB
  with `mariadbd --wsrep-recover` after an unclean shutdown) on port 4569. Once **every** node has answered, the node
  with the highest seqno bootstraps (the lowest ordinal on a tie) and the others join it, with IST or SST;
- while a node does not answer, the others wait and are not Ready: bootstrapping without it could lose its newer
  data;
- when the nodes belong to different clusters (different state UUIDs), they wait and log it, they never bootstrap;
- on a fresh install (every datadir is empty), replica 0 initialises the database and bootstraps.

`Parallel` also changes the probes of the MariaDB container:

- readiness: `healthcheck.sh --connect --galera_ready` (`wsrep_ready`: the node is in the primary component and
  synced), so the Services and rolling updates only count synced nodes;
- liveness: the server answers and `wsrep_connected` is `ON`. Galera keeps it `ON` while a node joins, receives a
  state transfer or waits for a primary component, and turns it `OFF` when the node must be restarted;
- startup (when `startupProbe.enabled`): `healthcheck.sh --connect --innodb_initialized`.

Liveness and startup also pass while the node waits for the election, and while it receives an SST with `mariabackup`
or `rsync` (the SST script keeps an `sst_in_progress` file in the datadir; `mariadbd` accepts no connection until the
transfer ends). A long SST therefore doesn't need a startup probe.

The probes connect as `root`: only the node that initialised the cluster has the `.my-healthcheck.cnf` file of the
image's entrypoint, nodes that joined by SST do not.

`galera.forceSafeToBootstrap` cannot be used with `Parallel` (it would bootstrap every node at once). To bootstrap
from a chosen node, for instance when a node is gone for good and the others wait for it, create a `.bootstrap` file
in its datadir. The node bootstraps at once (even while it waits) and removes the file:

```bash
kubectl exec <release>-mariadb-1 -- touch /var/lib/mysql/.bootstrap
```

Check the positions first: the election logs them (`kubectl logs <pod> | grep "Galera start"`), and bootstrapping
from a node with a lower seqno loses the transactions it is missing.

##### Switching an existing release to Parallel

`podManagementPolicy` is immutable on a StatefulSet, so `helm upgrade` fails with
`spec.podManagementPolicy: Invalid value: "Parallel": field is immutable`. Delete the StatefulSet without deleting its
pods and PVCs, then upgrade: the new StatefulSet adopts the running pods and replaces them one by one, each new pod
joining the running cluster.

```bash
kubectl delete statefulset <release>-mariadb --cascade=orphan
helm upgrade <release> <chart> --reuse-values --set galera.podManagementPolicy=Parallel
```

A rolling update waits for each new pod to be Ready. If the cluster is down when you upgrade (every node waits or
crash-loops), delete all its pods after the upgrade so that they start together with the new version.

#### Cluster Recovery

After an unclean shutdown (crash, OOM kill, node failure), `grastate.dat` holds `seqno: -1`. On start, each node
then recovers its Galera position from InnoDB (`mariadbd --wsrep-recover`) and passes it to `mariadbd` with
`--wsrep-start-position`, so that the cluster keeps its state UUID and restarted nodes can rejoin it with IST.

For cluster recovery scenarios, you may need to force bootstrap:

```yaml
galera:
  enabled: true
  forceSafeToBootstrap: true  # Use only in recovery scenarios
  recovery:
    enabled: true
    clusterBootstrap: true
```

#### Connecting to Galera Cluster

Connect to the cluster through the main service (load balanced):

```bash
kubectl exec -it pod/mdb-mariadb-0  -- mariadb -uroot -p$MARIADB_ROOT_PASSWORD -e \"SHOW GLOBAL STATUS LIKE 'wsrep_cluster%'\"
```


#### Galera Cluster Monitoring

Check cluster status inside the database:

```sql
SHOW STATUS LIKE 'wsrep_ready';
SHOW STATUS LIKE 'wsrep_cluster_size';
SHOW STATUS LIKE 'wsrep_local_state_comment';
```

Key status variables to monitor:
- `wsrep_cluster_size`: Number of nodes in cluster
- `wsrep_local_state_comment`: Should be "Synced" for healthy nodes
- `wsrep_ready`: Should be "ON" for ready nodes

### Galera Cluster Troubleshooting

#### Check Cluster Status

1. **Verify all nodes are running**:
   ```bash
   kubectl get pods -l app.kubernetes.io/name=mariadb
   kubectl get statefulset -l app.kubernetes.io/name=mariadb
   ```

2. **Check cluster status from database**:
   ```bash
   kubectl exec -it <pod-name> -- mysql -uroot -p<password> -e "SHOW STATUS LIKE 'wsrep_%'"
   ```

3. **Check individual node status**:
   ```sql
   SHOW STATUS LIKE 'wsrep_local_state_comment';  -- Should show "Synced"
   SHOW STATUS LIKE 'wsrep_cluster_size';         -- Should show total node count
   SHOW STATUS LIKE 'wsrep_ready';                -- Should be "ON"
   ```

4. **Check logs for errors**:
   ```bash
   kubectl exec <pod-name> -- tail -n 300 /var/lib/mysql/mariabackup.backup.log
   ```

5. **Check SST user permissions**:
   ```bash
   SHOW GRANTS FOR 'sstuser'@'%'; grep wsrep_sst_auth
   ```

   expected output:
   ```sql
   GRANT RELOAD, LOCK TABLES, PROCESS, REPLICATION CLIENT ON *.* TO 'sstuser'@'%';
   GRANT ALL PRIVILEGES ON *.* TO 'sstuser'@'localhost';
   ```

#### Common Issues and Solutions

1. **Cluster won't start (split-brain scenario)**:
   ```bash
   # Check grastate.dat on all nodes
   kubectl exec <pod-name> -- cat /var/lib/mysql/grastate.dat
   
   # Force bootstrap on the most advanced node
   helm upgrade <release-name> charts/mariadb --set galera.forceSafeToBootstrap=true
   # After cluster starts, disable force bootstrap
   helm upgrade <release-name> charts/mariadb --set galera.forceSafeToBootstrap=false
   ```

2. **Node stuck in joining state**:
   ```bash
   # Check SST logs
   kubectl logs <pod-name> | grep -i sst
   
   # Verify SST user credentials
   kubectl get secret <release-name>-mariadb-galera -o yaml
   ```

3. **Slow state transfers**:
   ```yaml
   galera:
     wsrepMethod: "mariabackup"  # Faster than mysqldump
     innodb:
       bufferPoolSize: "2G"      # Increase buffer pool
   ```

4. **Network connectivity issues**:
   ```bash
   # Test connectivity between pods
   kubectl exec <pod-1> -- nc -zv <pod-2-fqdn> 4567
   kubectl exec <pod-1> -- nc -zv <pod-2-fqdn> 4568
   kubectl exec <pod-1> -- nc -zv <pod-2-fqdn> 4444
   ```

5. **Recovery from complete cluster shutdown**:
   ```bash
   # Find the most advanced node (highest seqno)
   kubectl exec <pod-name> -- cat /var/lib/mysql/grastate.dat
   
   # Set safe_to_bootstrap=1 on the most advanced node
   kubectl exec <pod-name> -- sed -i 's/safe_to_bootstrap: 0/safe_to_bootstrap: 1/' /var/lib/mysql/grastate.dat
   
   # Or use force bootstrap flag
   helm upgrade <release-name> charts/mariadb --set galera.forceSafeToBootstrap=true
   ```

#### Galera Best Practices

- **Always use odd number of nodes** (3, 5, 7) to avoid split-brain
- **Enable pod anti-affinity** to spread nodes across different hosts
- **Monitor cluster size** regularly to detect node failures
- **Use dedicated storage** with good I/O performance
- **Configure proper resource limits** based on your workload
- **Regular backups** are essential even with clustering
- **Test recovery procedures** in non-production environments