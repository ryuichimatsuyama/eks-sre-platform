#!/bin/bash
# 負荷試験。使い方: bash loadtest/run.sh   (短い確認だけなら STAGES=5 STAGE_SECONDS=20)
# 影響: 本番に負荷をかける。注文も作られる (宛先は example.com)。ノードが増え、費用が一時的に上がる
# 中止: Ctrl+C。または kubectl delete namespace loadtest
set -u
cd "$(dirname "$0")"
MAX_NODES=${MAX_NODES:-5} # これを超えたら中止する。Datadogの無料プランで監視できる台数に合わせる
PODS=${PODS:-1}           # 負荷をかけるPodの数。1台で約200要求/秒まで
k() { kubectl "$@"; }
k config current-context | grep -q ':cluster/ex-terraform$' || { echo "対象のクラスタではない"; exit 1; }
[ -z "$(k get networkchaos,podchaos -A -o name 2>/dev/null)" ] || { echo "障害試験の最中"; exit 1; }
trap 'k delete namespace loadtest --ignore-not-found --wait=false >/dev/null; echo "$(date +%T) 負荷を終了"' EXIT
trap exit INT TERM HUP
IMAGE=$(k get deploy loadgenerator -n microservices-demo -o jsonpath='{.spec.template.spec.containers[0].image}')
k create namespace loadtest >/dev/null || exit 1
k create configmap load -n loadtest --from-file=load.py >/dev/null
# 新しいノードを待つ時間を見込み、全員が同じ時刻に始める
START_AT=$(($(date +%s) + ${START_DELAY:-150}))
k apply -f - >/dev/null <<Y
apiVersion: batch/v1
kind: Job
metadata:
  name: loadtest
  namespace: loadtest
spec:
  parallelism: $PODS
  completions: $PODS
  backoffLimit: 0
  activeDeadlineSeconds: 1800
  template:
    metadata:
      labels: {app: loadtest}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: load
          image: $IMAGE
          command: [python3, -u, /load/load.py]
          env:
            - {name: STAGES, value: "${STAGES:-25,50,100,200,400}"}
            - {name: STAGE_SECONDS, value: "${STAGE_SECONDS:-60}"}
            - {name: PODS, value: "$PODS"}
            - {name: START_AT, value: "$START_AT"}
          # 送る側が先に限界にならないよう、専用に1コアを確保する
          resources: {requests: {cpu: ${LOAD_CPU:-1000m}, memory: 512Mi}, limits: {memory: 1Gi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: load, mountPath: /load}]
      volumes: [{name: load, configMap: {name: load}}]
Y
lg() { k logs -n loadtest -l app=loadtest --tail=-1 --max-log-requests=50 2>/dev/null; }
until [ "$(k get pods -n loadtest --no-headers 2>/dev/null | grep -c ' Running ')" = "$PODS" ]; do
  [ "$(date +%s)" -gt $((START_AT - 5)) ] && { echo "負荷をかけるPodが間に合わない"; k get pods -n loadtest; exit 1; }
  sleep 3
done
echo "$(date +%T) 負荷をかけるPod ${PODS}台。開始は $(date -d @$START_AT +%T)"
while k get pods -n loadtest --no-headers | grep -q ' Running '; do
  n=$(k get nodes --no-headers | wc -l)
  echo "  $(date +%T) ノード$n $(k get pods -n microservices-demo --no-headers | awk '{split($1,a,"-"); t[a[1]]++; if ($2 !~ /^2\/2/) w++} END {for (s in t) if (t[s]>1) printf "%s=%d ", s, t[s]; printf "準備中=%d", w}')"
  [ "$n" -gt "$MAX_NODES" ] && { echo "ノードが${MAX_NODES}台を超えたので中止"; lg | python3 merge.py; exit 1; }
  # 1台が限度を超えて止まったら、全体を止める
  lg | grep -q "限度を超えた" && { echo "限度を超えたので中止"; sleep 3; break; }
  sleep 15
done
lg | if [ "$PODS" -gt 1 ]; then python3 merge.py; else cat; fi
