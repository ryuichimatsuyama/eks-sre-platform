#!/bin/bash
# 負荷試験。使い方: bash loadtest/run.sh   (短い確認だけなら STAGES=5 STAGE_SECONDS=20)
# 影響: 本番に負荷をかける。注文も作られる (宛先は example.com)。ノードが増え、費用が一時的に上がる
# 中止: Ctrl+C。または kubectl delete pod loadtest -n loadtest
set -u
cd "$(dirname "$0")"
MAX_NODES=${MAX_NODES:-5} # これを超えたら中止する。Datadogの無料プランで監視できる台数に合わせる
k() { kubectl "$@"; }
k config current-context | grep -q ':cluster/ex-terraform$' || { echo "対象のクラスタではない"; exit 1; }
[ -z "$(k get networkchaos,podchaos -A -o name 2>/dev/null)" ] || { echo "障害試験の最中"; exit 1; }
trap 'k delete namespace loadtest --ignore-not-found --wait=false >/dev/null; echo "$(date +%T) 負荷を終了"' EXIT
trap exit INT TERM HUP
IMAGE=$(k get deploy loadgenerator -n microservices-demo -o jsonpath='{.spec.template.spec.containers[0].image}')
k create namespace loadtest >/dev/null || exit 1
k create configmap load -n loadtest --from-file=load.py >/dev/null
k apply -f - >/dev/null <<Y
apiVersion: v1
kind: Pod
metadata:
  name: loadtest
  namespace: loadtest
spec:
  restartPolicy: Never
  activeDeadlineSeconds: 900
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: load
      image: $IMAGE
      command: [python3, -u, /load/load.py]
      env:
        - {name: STAGES, value: "${STAGES:-25,50,100,200,400}"}
        - {name: STAGE_SECONDS, value: "${STAGE_SECONDS:-60}"}
      # 送る側が先に限界にならないよう、専用に1コアを確保する
      resources: {requests: {cpu: ${LOAD_CPU:-1000m}, memory: 512Mi}, limits: {memory: 1Gi}}
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: load, mountPath: /load}]
  volumes: [{name: load, configMap: {name: load}}]
Y
k wait pod/loadtest -n loadtest --for=condition=Ready --timeout=180s >/dev/null || { k describe pod loadtest -n loadtest | tail -5; exit 1; }
# できたばかりのノードは、しばらくログを読めない。読めるまで待ち、結果を取りこぼさない
for _ in $(seq 1 30); do k logs loadtest -n loadtest >/dev/null 2>&1 && break; sleep 2; done
k logs -f loadtest -n loadtest &
while [ "$(k get pod loadtest -n loadtest -o jsonpath='{.status.phase}')" = Running ]; do
  n=$(k get nodes --no-headers | wc -l)
  echo "  $(date +%T) ノード$n $(k get pods -n microservices-demo --no-headers | awk '{split($1,a,"-"); t[a[1]]++; if ($2 !~ /^2\/2/) w++} END {for (s in t) if (t[s]>1) printf "%s=%d ", s, t[s]; printf "準備中=%d", w}')"
  [ "$n" -gt "$MAX_NODES" ] && { echo "ノードが${MAX_NODES}台を超えたので中止"; exit 1; }
  sleep 15
done
wait
