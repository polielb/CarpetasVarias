#!/bin/sh

# Script de instalación Kubernetes Master
# Adaptado para:
#   - Ubuntu 22.04.5 LTS
#   - enp0s3: 192.168.80.0/24 (NAT redKubernetes - comunicación inter-VMs)
#   - enp0s8: 172.16.10.0/24  (Host-Only - acceso desde Windows)
#   - CNI: Calico (reemplaza Weave)
#   - Pod CIDR: 10.244.0.0/16 (no colisiona con tus redes existentes)

KUBE_VERSION=1.31.0

# NOTA: Se usa 1.31.0 porque es la última versión estable con soporte
# completo en Ubuntu 22.04. La 1.35 aún no tiene paquetes estables para Jammy.
# Si querés usar 1.35 necesitás Ubuntu 24.04.

set -e


### Verificar versión Ubuntu
source /etc/lsb-release
if [ "$DISTRIB_RELEASE" != "22.04" ]; then
    echo "################################# "
    echo "############ WARNING ############ "
    echo "################################# "
    echo
    echo "Este script está configurado para Ubuntu 22.04!"
    echo "Estás usando: ${DISTRIB_DESCRIPTION}"
    echo "Presioná Ctrl+C para abortar, o cualquier tecla para continuar"
    read
fi


### Detectar plataforma
PLATFORM=`uname -p`

if [ "${PLATFORM}" == "aarch64" ]; then
  PLATFORM="arm64"
elif [ "${PLATFORM}" == "x86_64" ]; then
  PLATFORM="amd64"
else
  echo "${PLATFORM} debe ser amd64 o arm64/aarch64."
  exit 1
fi


### Hostname corto
short_hostname=$(hostname | cut -d. -f1)
hostnamectl set-hostname "$short_hostname"


### Configurar terminal
apt-get --allow-unauthenticated update
apt-get --allow-unauthenticated install -y bash-completion binutils
echo 'colorscheme ron' >> ~/.vimrc
echo 'set tabstop=2' >> ~/.vimrc
echo 'set shiftwidth=2' >> ~/.vimrc
echo 'set expandtab' >> ~/.vimrc
echo 'source <(kubectl completion bash)' >> ~/.bashrc
echo 'alias k=kubectl' >> ~/.bashrc
echo 'alias c=clear' >> ~/.bashrc
echo 'complete -F __start_kubectl k' >> ~/.bashrc
sed -i '1s/^/force_color_prompt=yes\n/' ~/.bashrc


### Deshabilitar swap
swapoff -a
sed -i '/\sswap\s/ s/^\(.*\)$/#\1/g' /etc/fstab


### Limpiar instalaciones previas
kubeadm reset -f || true
crictl rm --force $(crictl ps -a -q) || true
apt-mark unhold kubelet kubeadm kubectl kubernetes-cni || true
apt-get remove -y docker.io containerd kubelet kubeadm kubectl kubernetes-cni || true
apt-get autoremove -y
systemctl daemon-reload


### Instalar dependencias
apt-get update
apt-get install -y apt-transport-https ca-certificates curl gnupg


### Repositorios Kubernetes
mkdir -p /etc/apt/keyrings
rm -f /etc/apt/keyrings/kubernetes-1-31-apt-keyring.gpg
curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.31/deb/Release.key | \
  sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-1-31-apt-keyring.gpg

echo > /etc/apt/sources.list.d/kubernetes.list
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-1-31-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.31/deb/ /" | \
  sudo tee -a /etc/apt/sources.list.d/kubernetes.list

apt-get --allow-unauthenticated update
apt-get --allow-unauthenticated install -y \
  containerd \
  kubelet=${KUBE_VERSION}-1.1 \
  kubeadm=${KUBE_VERSION}-1.1 \
  kubectl=${KUBE_VERSION}-1.1 \
  kubernetes-cni

apt-mark hold kubelet kubeadm kubectl


### Configurar módulos del kernel para containerd
cat <<EOF | sudo tee /etc/modules-load.d/containerd.conf
overlay
br_netfilter
EOF

sudo modprobe overlay
sudo modprobe br_netfilter

cat <<EOF | sudo tee /etc/sysctl.d/99-kubernetes-cri.conf
net.bridge.bridge-nf-call-iptables  = 1
net.ipv4.ip_forward                 = 1
net.bridge.bridge-nf-call-ip6tables = 1
EOF

sudo sysctl --system
sudo mkdir -p /etc/containerd


### Configurar containerd con SystemdCgroup habilitado (requerido para Calico)
containerd config default | sudo tee /etc/containerd/config.toml > /dev/null

# Habilitar SystemdCgroup (CRÍTICO para que Calico funcione correctamente)
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml

# Actualizar la imagen de pause a la versión correcta para k8s 1.31
sudo sed -i 's|sandbox_image = "registry.k8s.io/pause:3.6"|sandbox_image = "registry.k8s.io/pause:3.10"|g' /etc/containerd/config.toml


### Configurar crictl para usar containerd
cat <<EOF | sudo tee /etc/crictl.yaml
runtime-endpoint: unix:///run/containerd/containerd.sock
image-endpoint: unix:///run/containerd/containerd.sock
timeout: 10
debug: false
EOF


### Iniciar servicios
systemctl daemon-reload
systemctl enable containerd
systemctl restart containerd
systemctl enable kubelet && systemctl start kubelet


### Detectar IP de la interfaz NAT (enp0s3 - 192.168.80.x)
# Esta IP se usa para la comunicación entre nodos del cluster
MASTER_IP=$(ip -4 addr show enp0s3 | grep -oP '(?<=inet\s)\d+(\.\d+){3}')
echo "IP del master (enp0s3 / NAT redKubernetes): ${MASTER_IP}"


### Inicializar cluster Kubernetes
# --apiserver-advertise-address: usa la IP de la red NAT (enp0s3)
#   para que el worker pueda comunicarse con el master
# --pod-network-cidr: 10.244.0.0/16 es el CIDR de pods para Calico
#   NO colisiona con 192.168.80.0/24 ni con 172.16.10.0/24
rm -f /root/.kube/config
kubeadm init \
  --kubernetes-version=${KUBE_VERSION} \
  --apiserver-advertise-address=${MASTER_IP} \
  --pod-network-cidr=10.244.0.0/16 \
  --ignore-preflight-errors=NumCPU \
  --skip-token-print

mkdir -p ~/.kube
sudo cp -i /etc/kubernetes/admin.conf ~/.kube/config
sudo chown $(id -u):$(id -g) ~/.kube/config


### Instalar Calico CNI
# Calico es más robusto que Weave, soporta NetworkPolicy avanzadas
# y funciona perfectamente en Ubuntu 22.04 con containerd

echo "Instalando Calico CNI..."

# Instalar el operador de Calico
kubectl create -f https://raw.githubusercontent.com/projectcalico/calico/v3.28.0/manifests/tigera-operator.yaml

# Esperar a que el operador esté listo
echo "Esperando al operador de Calico..."
sleep 15

# Crear la configuración de Calico con el CIDR correcto
cat <<EOF | kubectl apply -f -
apiVersion: operator.tigera.io/v1
kind: Installation
metadata:
  name: default
spec:
  calicoNetwork:
    ipPools:
    - blockSize: 26
      cidr: 10.244.0.0/16
      encapsulation: VXLANCrossSubnet
      natOutgoing: Enabled
      nodeSelector: all()
---
apiVersion: operator.tigera.io/v1
kind: APIServer
metadata:
  name: default
spec: {}
EOF

echo "Esperando a que Calico esté completamente listo (puede tardar 2-3 minutos)..."
kubectl wait --for=condition=Ready pods --all -n calico-system --timeout=300s || true
kubectl wait --for=condition=Ready pods --all -n calico-apiserver --timeout=120s || true

# Reiniciar CoreDNS para asegurar que use Calico
kubectl -n kube-system rollout restart deployment/coredns
echo "Esperando a que CoreDNS esté listo..."
kubectl -n kube-system wait --for=condition=Ready pod -l k8s-app=kube-dns --timeout=120s || true

echo ""
echo "======================================================"
echo "  Cluster Kubernetes inicializado correctamente!"
echo "======================================================"
echo ""
echo "  Master IP (NAT / inter-nodos): ${MASTER_IP}"
echo "  Pod CIDR:                      10.244.0.0/16"
echo "  CNI:                           Calico v3.28"
echo ""
echo "  Podés acceder al cluster desde Windows con:"
echo "  kubectl --server=https://172.16.10.x:6443"
echo "  (reemplazá con la IP Host-Only de esta VM)"
echo ""
echo "======================================================"
echo "  COMANDO PARA UNIR EL WORKER NODE:"
echo "======================================================"
kubeadm token create --print-join-command --ttl 0
