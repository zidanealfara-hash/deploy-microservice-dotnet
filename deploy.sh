#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="$ROOT/config/deployment.json"
LOG_DIR="$ROOT/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/deploy-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: command '$1' tidak ditemukan."; exit 1; }; }
need python3
[[ -f "$CONFIG" ]] || { echo "Config tidak ditemukan: $CONFIG"; exit 1; }
python3 -m json.tool "$CONFIG" >/dev/null || { echo "JSON config tidak valid."; exit 1; }

# JSON values are read through Python; all service configuration stays in deployment.json.
cfg() { python3 - "$CONFIG" "$@" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
v=d
for k in sys.argv[2:]:
    if isinstance(v,dict): v=v.get(k)
    elif isinstance(v,list): v=v[int(k)]
    else: v=None
    if v is None: break
if isinstance(v,(dict,list)): print(json.dumps(v))
elif v is not None: print(str(v))
PY
}
service_names() { python3 - "$CONFIG" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
for n,s in d.get("services",{}).items():
    if s.get("enabled",True): print(n)
PY
}
service_value() { cfg services "$1" "$2"; }
global_value() { cfg global "$1"; }
safe_name() { [[ "$1" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; }

select_services() {
  mapfile -t ALL_SERVICES < <(service_names)
  ((${#ALL_SERVICES[@]})) || { echo "Tidak ada service enabled."; exit 1; }
  echo "Service tersedia:"
  local i=1
  for s in "${ALL_SERVICES[@]}"; do printf '  %d) %s\n' "$i" "$s"; ((i+=1)); done
  echo "  a) Semua service enabled"
  read -r -p "Pilih service [a/nomor]: " choice
  if [[ "$choice" == "a" || "$choice" == "A" ]]; then SELECTED=("${ALL_SERVICES[@]}"); return; fi
  [[ "$choice" =~ ^[0-9]+$ ]] && ((choice>=1 && choice<=${#ALL_SERVICES[@]})) || { echo "Pilihan tidak valid."; exit 1; }
  SELECTED=("${ALL_SERVICES[$((choice-1))]}")
}

confirm() { local answer; read -r -p "$1 [ketik YES]: " answer; [[ "$answer" == "YES" ]]; }

prepare_source() {
  local svc="$1" repo branch dir
  repo="$(service_value "$svc" repo)"; branch="$(service_value "$svc" branch)"
  [[ -n "$branch" && "$branch" != "None" ]] || branch="$(global_value default_branch)"
  dir="$ROOT/$(global_value project_root)/$svc"
  mkdir -p "$(dirname "$dir")"
  if [[ -d "$dir/.git" ]]; then
    git -C "$dir" fetch origin "$branch"
    git -C "$dir" checkout "$branch"
    git -C "$dir" pull --ff-only origin "$branch"
  else
    git clone --branch "$branch" --single-branch "$repo" "$dir"
  fi
  printf '%s' "$dir"
}

build_image() {
  local svc="$1" dir image dll runtime
  dir="$(prepare_source "$svc")"
  image="$(service_value "$svc" image)"
  dll="$(service_value "$svc" entry_dll)"
  runtime="$(service_value "$svc" dotnet_version)"
  [[ -n "$image" && -n "$dll" ]] || { echo "Config image/entry_dll kosong untuk $svc"; return 1; }
  cat > "$dir/Dockerfile.universal-deployment" <<EOF
FROM mcr.microsoft.com/dotnet/aspnet:${runtime:-8.0}
WORKDIR /app
COPY . .
ENV ASPNETCORE_URLS=http://+:$(service_value "$svc" app_port)
EXPOSE $(service_value "$svc" app_port)
ENTRYPOINT ["dotnet", "$dll"]
EOF
  docker build -f "$dir/Dockerfile.universal-deployment" -t "$image:latest" "$dir"
}

mounts_json() { service_value "$1" mounts; }
bootstrap_docker_mounts() {
  local svc="$1" image="$2" mjson tmp cid source target kind
  mjson="$(mounts_json "$svc")"
  while IFS=$'\t' read -r kind source target; do
    [[ -n "$source" && -n "$target" ]] || continue
    [[ "$source" = /* ]] || source="$ROOT/$source"
    local should_seed=0
    if [[ "$kind" == "file" ]]; then
      [[ -f "$source" ]] || should_seed=1
    else
      [[ -d "$source" ]] || should_seed=1
      if [[ -d "$source" && -z "$(find "$source" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
        should_seed=1
      fi
    fi
    if (( should_seed )); then
      mkdir -p "$(dirname "$source")"
      tmp="$(docker create "$image")"
      cid="$tmp"
      echo "Bootstrap mount: menyalin default '$target' dari image ke '$source'..."
      if [[ "$kind" == "file" ]]; then
        if ! docker cp "$cid:$target" "$source"; then
          docker rm "$cid" >/dev/null 2>&1 || true
          echo "ERROR: file '$target' tidak ditemukan di image $image."
          echo "Pastikan target mount sama dengan lokasi file konfigurasi di dalam image."
          return 1
        fi
      else
        mkdir -p "$source"
        if ! docker cp "$cid:$target/." "$source/"; then
          docker rm "$cid" >/dev/null 2>&1 || true
          echo "ERROR: directory '$target' tidak ditemukan di image $image."
          return 1
        fi
      fi
      docker rm "$cid" >/dev/null
      echo "Bootstrap selesai: $source"
    fi
  done < <(python3 - "$mjson" <<'PY'
import json,sys
for m in json.loads(sys.argv[1]):
 print(str(m.get("type","file"))+"\t"+str(m.get("source",""))+"\t"+str(m.get("target","")))
PY
)
}

docker_deploy_one() {
  local svc="$1" image cname port net mjson
  image="$(service_value "$svc" image):latest"
  cname="$(service_value "$svc" container_name)"
  [[ -n "$cname" ]] || cname="$svc"
  port="$(service_value "$svc" host_port):$(service_value "$svc" app_port)"
  net="$(global_value docker_network)"
  docker image inspect "$image" >/dev/null 2>&1 || build_image "$svc"
  bootstrap_docker_mounts "$svc" "$image"
  docker network inspect "$net" >/dev/null 2>&1 || docker network create "$net"
  docker rm -f "$cname" >/dev/null 2>&1 || true
  local args=(docker run -d --restart unless-stopped --name "$cname" --network "$net" -p "$port")
  mjson="$(mounts_json "$svc")"
  while IFS=$'\t' read -r source target ro; do
    [[ -n "$source" ]] || continue
    [[ "$source" = /* ]] || source="$ROOT/$source"
    [[ -e "$source" ]] || { echo "Mount source tidak ditemukan: $source"; return 1; }
    args+=( -v "$source:$target$( [[ "$ro" == "True" ]] && printf ':ro' )" )
  done < <(python3 - "$mjson" <<'PY'
import json,sys
for m in json.loads(sys.argv[1]):
 print(str(m.get("source",""))+"\t"+str(m.get("target",""))+"\t"+str(m.get("read_only",False)))
PY
)
  "${args[@]}" "$image"
  local timeout; timeout="$(service_value "$svc" startup_timeout)"
  sleep 3
  if [[ "$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null || true)" != "true" ]]; then
    echo "FAILED: $svc"; docker logs --tail 100 "$cname" || true; return 1
  fi
  echo "SUCCESS: $svc running (startup_timeout configured: ${timeout:-60}s)"
}

kube_apply_one() {
  local svc="$1" image appport ns manifest
  image="$(service_value "$svc" image):latest"
  appport="$(service_value "$svc" app_port)"
  ns="$(global_value namespace)"
  manifest="$(mktemp)"
  python3 - "$CONFIG" "$svc" "$ROOT" "$ns" "$manifest" <<'PY'
import json,sys,os
cfg=json.load(open(sys.argv[1])); svc=sys.argv[2]; root=os.path.abspath(sys.argv[3]); ns=sys.argv[4]; out=sys.argv[5]
s=cfg["services"][svc]; docs=[]
image=s["image"]+":latest"
def volname(i): return "mount-"+str(i)
def pvcname(m):
    raw=svc+"-"+m.get("name","data")
    return raw.lower().replace("_","-").replace("_","-")
mounts=s.get("mounts",[])
init=[]
volumes=[]
main_mounts=[]
for i,m in enumerate(mounts):
    kind=m.get("type","file")
    source=m.get("source","")
    target=m.get("target","")
    if not source or not target:
        raise SystemExit("Mount source/target kosong: "+str(m))
    hostpath=source if os.path.isabs(source) else os.path.join(root,source)
    k=m.get("kubernetes",{})
    use_pvc=bool(k.get("pvc",False))
    if use_pvc:
        name=pvcname(m)
        if kind=="file":
            host_dir=os.path.dirname(hostpath)
            filename=os.path.basename(hostpath)
            if not filename: raise SystemExit("Source file tidak valid: "+source)
            os.makedirs(host_dir,exist_ok=True)
            pv_path=host_dir
            subpath=filename
        elif kind=="directory":
            os.makedirs(hostpath,exist_ok=True)
            pv_path=hostpath
            subpath=None
        else:
            raise SystemExit("Mount type harus 'file' atau 'directory': "+str(kind))
        cap=k.get("capacity","1Gi")
        modes=k.get("access_modes",["ReadWriteOnce"])
        sc=k.get("storage_class","paymenthub-local")
        reclaim=k.get("reclaim_policy","Retain")
        docs.extend([
          {"apiVersion":"v1","kind":"PersistentVolume","metadata":{"name":name+"-pv","labels":{"app.kubernetes.io/managed-by":"universal-deployment","universal-deployment/service":svc}},"spec":{"capacity":{"storage":cap},"accessModes":modes,"persistentVolumeReclaimPolicy":reclaim,"storageClassName":sc,"hostPath":{"path":pv_path,"type":"DirectoryOrCreate"}}},
          {"apiVersion":"v1","kind":"PersistentVolumeClaim","metadata":{"name":name,"namespace":ns,"labels":{"app.kubernetes.io/managed-by":"universal-deployment","universal-deployment/service":svc}},"spec":{"accessModes":modes,"storageClassName":sc,"resources":{"requests":{"storage":cap}},"volumeName":name+"-pv"}}
        ])
        volumes.append({"name":volname(i),"persistentVolumeClaim":{"claimName":name}})
        # Bootstrap from the application image into an empty hostPath/PVC, without overwriting user edits.
        if kind=="file":
            cmd="if [ ! -s /bootstrap/"+subpath+" ]; then mkdir -p /bootstrap; cp "+json.dumps(target)+" /bootstrap/"+json.dumps(subpath)+"; fi"
        else:
            cmd="if [ -z \"$(ls -A /bootstrap 2>/dev/null)\" ]; then mkdir -p /bootstrap; cp -a "+json.dumps(target.rstrip("/")+"/.")+" /bootstrap/; fi"
        init.append({"name":"bootstrap-"+str(i),"image":image,"imagePullPolicy":"IfNotPresent","command":["/bin/sh","-c"],"args":[cmd],"volumeMounts":[{"name":volname(i),"mountPath":"/bootstrap"}]})
        vm={"name":volname(i),"mountPath":target,"readOnly":bool(m.get("read_only",False))}
        if subpath is not None: vm["subPath"]=subpath
        main_mounts.append(vm)
    else:
        if kind=="file":
            os.makedirs(os.path.dirname(hostpath),exist_ok=True)
            subpath=os.path.basename(hostpath)
            # hostPath must be a directory; file is selected with subPath.
            volumes.append({"name":volname(i),"hostPath":{"path":os.path.dirname(hostpath),"type":"DirectoryOrCreate"}})
            main_mounts.append({"name":volname(i),"mountPath":target,"subPath":subpath,"readOnly":bool(m.get("read_only",False))})
        elif kind=="directory":
            os.makedirs(hostpath,exist_ok=True)
            volumes.append({"name":volname(i),"hostPath":{"path":hostpath,"type":"DirectoryOrCreate"}})
            main_mounts.append({"name":volname(i),"mountPath":target,"readOnly":bool(m.get("read_only",False))})
        else:
            raise SystemExit("Mount type harus 'file' atau 'directory': "+str(kind))
dep={"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":svc,"namespace":ns,"labels":{"app.kubernetes.io/managed-by":"universal-deployment"}},"spec":{"replicas":int(s.get("replicas",1)),"selector":{"matchLabels":{"app":svc}},"template":{"metadata":{"labels":{"app":svc}},"spec":{"initContainers":init,"containers":[{"name":svc,"image":image,"imagePullPolicy":"IfNotPresent","ports":[{"containerPort":int(s["app_port"])}],"volumeMounts":main_mounts}],"volumes":volumes}}}}
docs.append(dep)
docs.append({"apiVersion":"v1","kind":"Service","metadata":{"name":svc,"namespace":ns},"spec":{"selector":{"app":svc},"ports":[{"port":int(s["app_port"]),"targetPort":int(s["app_port"])}]}})
with open(out,"w") as f:
 for d in docs: f.write(json.dumps(d)+"\n---\n")
PY
  kubectl apply -f "$manifest"
  rm -f "$manifest"
  kubectl rollout status "deployment/$svc" -n "$ns" --timeout=180s
}

deploy_platform() {
  local platform="$1"
  if [[ "$platform" == "docker" ]]; then
    need docker
    for s in "${SELECTED[@]}"; do echo "=== Docker deploy: $s ==="; docker_deploy_one "$s"; done
  else
    need kubectl
    local ns; ns="$(global_value namespace)"
    kubectl get namespace "$ns" >/dev/null 2>&1 || kubectl create namespace "$ns"
    for s in "${SELECTED[@]}"; do echo "=== Kubernetes deploy: $s ==="; kube_apply_one "$s"; done
  fi
}

uninstall_docker_one() {
  local svc="$1" cname image
  cname="$(service_value "$svc" container_name)"; [[ -n "$cname" ]] || cname="$svc"
  image="$(service_value "$svc" image):latest"
  docker rm -f "$cname" >/dev/null 2>&1 || true
  docker image rm "$image" >/dev/null 2>&1 || true
  echo "Container dan image milik $svc dihapus."
}
uninstall_kube_one() {
  local svc="$1" ns
  ns="$(global_value namespace)"
  kubectl delete deployment "$svc" -n "$ns" --ignore-not-found
  kubectl delete service "$svc" -n "$ns" --ignore-not-found
  while IFS= read -r pvc; do
    [[ -n "$pvc" ]] || continue
    kubectl delete pvc "$pvc" -n "$ns" --ignore-not-found
    # PV is removed only when its deterministic name belongs to this service.
    kubectl delete pv "${pvc}-pv" --ignore-not-found
  done < <(python3 - "$CONFIG" "$svc" <<'PY'
import json,sys
s=json.load(open(sys.argv[1]))["services"][sys.argv[2]]
for m in s.get("mounts",[]):
 if m.get("kubernetes",{}).get("pvc"): print((sys.argv[2]+"-"+m.get("name","data")).lower().replace("_","-"))
PY
)
}
uninstall_platform() {
  local platform="$1" s
  if [[ "$platform" == docker ]]; then need docker; else need kubectl; fi
  for s in "${SELECTED[@]}"; do
    if [[ "$platform" == docker ]]; then uninstall_docker_one "$s"; else uninstall_kube_one "$s"; fi
  done
  if [[ "$platform" == docker ]]; then
    local net; net="$(global_value docker_network)"
    if confirm "Hapus network Docker '$net' jika tidak dipakai container lain?"; then
      if [[ -z "$(docker network inspect -f '{{range .Containers}}{{.Name}}{{\"\\n\"}}{{end}}' "$net" 2>/dev/null || true)" ]]; then docker network rm "$net" || true; else echo "Network masih dipakai; tidak dihapus."; fi
    fi
  fi
  if [[ "$platform" == kubernetes ]]; then
    local ns; ns="$(global_value namespace)"
    if confirm "Hapus namespace '$ns' beserta seluruh resource di dalamnya?"; then kubectl delete namespace "$ns"; fi
  fi
  if confirm "Hapus folder data/mount milik service terpilih di volumes/? Tindakan ini menghapus data permanen."; then
    for s in "${SELECTED[@]}"; do
      while IFS= read -r p; do [[ -n "$p" ]] && rm -rf -- "$ROOT/$p"; done < <(python3 - "$CONFIG" "$s" <<'PY'
import json,sys,os
for m in json.load(open(sys.argv[1]))["services"][sys.argv[2]].get("mounts",[]):
 p=m.get("source","")
 if p.startswith("volumes/"): print(p)
PY
)
    done
  fi
}

offline_export() {
  need docker
  local bundle="$ROOT/offline/universal-images-$(date +%Y%m%d-%H%M%S).tar.gz"
  local images=()
  for s in "${SELECTED[@]}"; do
    local img; img="$(service_value "$s" image):latest"
    docker image inspect "$img" >/dev/null 2>&1 || build_image "$s"
    images+=("$img")
  done
  local tmp; tmp="$(mktemp -d)"
  docker save "${images[@]}" -o "$tmp/images.tar"
  cp "$CONFIG" "$tmp/deployment.json"
  printf '%s\n' "${SELECTED[@]}" > "$tmp/services.txt"
  tar -czf "$bundle" -C "$tmp" .
  rm -rf "$tmp"
  echo "Offline bundle dibuat: $bundle"
}

offline_import() {
  local bundle platform tmp socket
  read -r -p "Path bundle .tar.gz: " bundle
  [[ -f "$bundle" ]] || { echo "File tidak ditemukan."; return 1; }
  echo "Target import + deploy: 1) Docker  2) Kubernetes (RKE2/containerd)"
  read -r -p "Pilih [1/2]: " platform
  tmp="$(mktemp -d)"
  if ! tar -xzf "$bundle" -C "$tmp"; then
    rm -rf "$tmp"; echo "Bundle tidak valid atau gagal diekstrak."; return 1
  fi
  [[ -s "$tmp/images.tar" && -s "$tmp/deployment.json" && -s "$tmp/services.txt" ]] || {
    rm -rf "$tmp"; echo "Isi bundle tidak lengkap (images.tar/deployment.json/services.txt)."; return 1;
  }
  python3 -m json.tool "$tmp/deployment.json" >/dev/null || {
    rm -rf "$tmp"; echo "deployment.json di bundle tidak valid."; return 1;
  }
  mapfile -t SELECTED < "$tmp/services.txt"
  ((${#SELECTED[@]})) || { rm -rf "$tmp"; echo "Daftar service di bundle kosong."; return 1; }
  # Use the configuration captured in the bundle for this import/deploy only.
  local OLD_CONFIG="$CONFIG"
  CONFIG="$tmp/deployment.json"
  for svc in "${SELECTED[@]}"; do
    [[ -n "$(service_value "$svc" image)" && -n "$(service_value "$svc" app_port)" ]] || {
      CONFIG="$OLD_CONFIG"; rm -rf "$tmp"; echo "Service '$svc' tidak cocok dengan deployment.json bundle."; return 1;
    }
  done
  if [[ "$platform" == 1 ]]; then
    need docker
    echo "1/2 Import image ke Docker..."
    docker load -i "$tmp/images.tar"
    echo "2/2 Menjalankan container dari image bundle..."
    deploy_platform docker
  elif [[ "$platform" == 2 ]]; then
    need kubectl; need ctr
    socket="$(global_value containerd_socket)"
    [[ -n "$socket" && "$socket" != "None" ]] || socket="/run/k3s/containerd/containerd.sock"
    echo "1/2 Import image ke containerd RKE2..."
    ctr --address "$socket" -n k8s.io images import "$tmp/images.tar"
    echo "2/2 Deploy dan menunggu rollout Kubernetes..."
    deploy_platform kubernetes
  else
    CONFIG="$OLD_CONFIG"; rm -rf "$tmp"; echo "Pilihan tidak valid."; return 1
  fi
  CONFIG="$OLD_CONFIG"
  rm -rf "$tmp"
  echo "Selesai: image dari bundle sudah di-import dan service terpilih sudah di-deploy."
}

main_menu() {
  echo "========================================"
  echo " Universal Deployment v3.2.0"
  echo "========================================"
  echo "1) Deploy"
  echo "2) Uninstall"
  echo "3) Export offline bundle"
  echo "4) Import offline bundle"
  echo "5) Status"
  echo "0) Keluar"
  read -r -p "Pilih menu: " action
  case "$action" in
    1|2)
      echo "Platform: 1) Docker  2) Kubernetes"
      read -r -p "Pilih platform: " p
      case "$p" in 1) platform=docker;; 2) platform=kubernetes;; *) echo "Pilihan tidak valid."; return;; esac
      select_services
      if [[ "$action" == 1 ]]; then deploy_platform "$platform"
      else
        echo "PERHATIAN: uninstall menghapus workload dan image (Docker)."
        confirm "Lanjut uninstall service terpilih?" || return
        uninstall_platform "$platform"
      fi ;;
    3) select_services; offline_export ;;
    4) offline_import ;;
    5)
      echo "Status Docker:"
      if command -v docker >/dev/null 2>&1; then docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'; else echo "Docker CLI tidak tersedia."; fi
      echo "Status Kubernetes:"
      if command -v kubectl >/dev/null 2>&1; then kubectl get deploy,svc,pvc -n "$(global_value namespace)" 2>/dev/null || true; else echo "kubectl tidak tersedia."; fi ;;
    0) exit 0 ;;
    *) echo "Pilihan tidak valid." ;;
  esac
}
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  echo "Jalankan ./deploy.sh untuk menu interaktif. Semua konfigurasi ada di config/deployment.json."
  exit 0
fi
main_menu
