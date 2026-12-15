#!/bin/bash

set -e  # Arrête le script si une commande échoue

# Fix DNS pour éviter le crash "no such host" de K3d vers GitHub
rm -f /etc/resolv.conf
echo "nameserver 8.8.8.8" > /etc/resolv.conf
echo "nameserver 1.1.1.1" >> /etc/resolv.conf

echo "--- Mise à jour du système ---"
export DEBIAN_FRONTEND=noninteractive # meme si on est en -y certaines commandes demandent une confirmation, on force le mode non interactif
apt-get update -y
apt-get upgrade -y

echo "--- Installation des dépendances ---"
apt-get install -y \
    curl \
    wget \
    git \
    openssl \
    apt-transport-https \
    ca-certificates \
    gnupg \
    lsb-release

echo "--- Installation de Docker ---"
curl -fsSL https://get.docker.com | sh -
systemctl enable docker # démarre Docker au démarrage du système
systemctl start docker # démarre Docker immédiatement (pas besoin de redémarrer la machine)
usermod -aG docker vagrant  # permet d'utiliser docker sans sudo pour l'utilisateur 'vagrant'

echo "--- Installation de Kubectl, rend kubectl exécutable, le déplace dans le PATH ---"
curl -sSL -o /usr/local/bin/kubectl "https://dl.k8s.io/release/$(curl -sL https://dl.k8s.io/release/stable.txt)/bin/linux/arm64/kubectl"
chmod +x /usr/local/bin/kubectl

echo "--- Installation de k3d ---"
curl -s https://raw.githubusercontent.com/k3d-io/k3d/main/install.sh | bash

echo "--- Installation de ArgoCD CLI---"
curl -sSL -o /usr/local/bin/argocd https://github.com/argoproj/argo-cd/releases/latest/download/argocd-linux-arm64
chmod +x /usr/local/bin/argocd

echo "--- Installation de Helm (v4) ---"
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4 | bash
helm version

# On recupère l'adresse IP de la VM (port forwarding Argo CD + nom de domaine de GitLab)
VM_IP=$(ip -4 -o addr show dev eth0 scope global | awk '{print $4}' | cut -d/ -f1 | head -n1)

# GitLab a besoin d'un nom de domaine. sslip.io est un DNS public qui renvoie l'IP contenue dans le nom :
# gitlab.<VM_IP>.sslip.io -> <VM_IP>, donc rien à configurer sur le Mac.
GITLAB_DOMAIN="${VM_IP}.sslip.io"
GITLAB_HOST="gitlab.${GITLAB_DOMAIN}"
# Le dépôt de l'application, copié depuis GitHub vers le GitLab local
GITHUB_REPO="https://github.com/Spike-hd/hduflos-iot.git"
GITLAB_PROJECT="root/hduflos-iot"
# Adresse du dépôt vue depuis l'intérieur du cluster (service GitLab) : c'est celle qu'utilise Argo CD.
# Doit être identique au repoURL de k3d/application.yml.
GITLAB_REPO_URL="http://gitlab-webservice-default.gitlab.svc:8181/${GITLAB_PROJECT}.git"

echo "--- Création du cluster K3d ---"
# Probleme avec certaines images qui faisaient exit le cloud-controller-manager : https://github.com/k3s-io/k3s/issues/7328,
# on utilise une image plus récente de k3s pour éviter ce problème
# Les deux ports pointent sur le Traefik du cluster :
#  - 8085 : l'application déployée par Argo CD (comme en p3)
#  - 80   : GitLab, qui doit être sur le port 80 (le chart ne gère pas de port dans son URL)
k3d cluster create cluster-bonus --image rancher/k3s:v1.35.10-k3s1 \
    --port "8085:80@loadbalancer" \
    --port "80:80@loadbalancer"

echo "--- Configuration du kubeconfig ---"
k3d kubeconfig merge cluster-bonus --kubeconfig-merge-default --kubeconfig-switch-context

echo "--- Création des namespaces ---"
kubectl create namespace argocd
kubectl create namespace dev
kubectl create namespace gitlab

echo "--- Installation de Argo CD ---"
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml --server-side --force-conflicts
kubectl wait --for=condition=available --timeout=300s deployment/argocd-server -n argocd

echo "--- GitLab : déploiement de PostgreSQL et Redis (plus inclus dans le chart depuis GitLab 19) ---"
kubectl create secret generic gitlab-postgresql-password -n gitlab \
    --from-literal=password="$(openssl rand -hex 16)"
kubectl apply -f /vagrant/confs/postgresql.yaml -f /vagrant/confs/redis.yaml
kubectl rollout status deployment/postgresql -n gitlab --timeout=600s
kubectl rollout status deployment/redis -n gitlab --timeout=300s

echo "--- GitLab : installation de la dernière version avec Helm ---"
helm repo add gitlab https://charts.gitlab.io
helm repo update
helm upgrade --install gitlab gitlab/gitlab \
    --namespace gitlab \
    --values /vagrant/confs/gitlab-values.yaml \
    --set global.hosts.domain="$GITLAB_DOMAIN" \
    --timeout 900s

echo "--- GitLab : attente des migrations de la base puis du démarrage (10 à 20 min) ---"
kubectl wait --for=condition=complete job -l app=migrations -n gitlab --timeout=1800s
kubectl rollout status deployment/gitlab-webservice-default -n gitlab --timeout=1200s

# La VM résout GitLab elle-même (127.0.0.1:80 -> load balancer k3d -> Traefik), sans dépendre de sslip.io
grep -q " $GITLAB_HOST\$" /etc/hosts || echo "127.0.0.1 $GITLAB_HOST" >> /etc/hosts
# On attend que GitLab réponde vraiment à travers l'ingress
timeout 600 bash -c "until curl -sf -o /dev/null http://$GITLAB_HOST/users/sign_in; do sleep 10; done"

# Mot de passe de root, généré par le chart (64 caractères alphanumériques)
GITLAB_PASSWORD=$(kubectl get secret gitlab-gitlab-initial-root-password -n gitlab -o jsonpath='{.data.password}' | base64 -d)

echo "--- GitLab : copie du dépôt de l'application depuis GitHub ---"
# Un "git push" vers un projet qui n'existe pas encore le crée (projet privé de root)
rm -rf /tmp/app-repo
git clone "$GITHUB_REPO" /tmp/app-repo
git -C /tmp/app-repo push "http://root:${GITLAB_PASSWORD}@${GITLAB_HOST}/${GITLAB_PROJECT}.git" main
rm -rf /tmp/app-repo

echo "--- Argo CD : accès au dépôt GitLab ---"
# Le projet est privé : on donne à Argo CD les identifiants du dépôt via un secret "repository"
kubectl create secret generic gitlab-repo -n argocd \
    --from-literal=type=git \
    --from-literal=url="$GITLAB_REPO_URL" \
    --from-literal=username=root \
    --from-literal=password="$GITLAB_PASSWORD"
kubectl label secret gitlab-repo -n argocd argocd.argoproj.io/secret-type=repository

echo "--- Déploiement de l'application (source : GitLab) ---"
kubectl apply -f /vagrant/k3d/application.yml -n argocd

# Attendre qu'Argo CD ait synchronisé l'application depuis GitLab
kubectl wait \
    --for=jsonpath='{.status.sync.status}'=Synced \
    application/playground -n argocd --timeout=300s

# On rollout le déploiement pour attendre que le pod soit pret
kubectl rollout status deployment/deployment -n dev --timeout=300s

echo "--- Création des ports de forwarding ---"
# nohup + redirection : sinon le port-forward meurt quand la session de provisioning Vagrant se ferme.
# Boucle : il se relance tout seul si le pod argocd-server est remplacé.
nohup bash -c "while true; do kubectl port-forward --address $VM_IP -n argocd svc/argocd-server 8080:443; sleep 2; done" \
    > /var/log/port-forward-argocd.log 2>&1 &

echo "=== Installation terminée ! ==="
echo "Cluster K3d : $(k3d cluster list)"
echo "Nodes : $(kubectl get nodes)"
echo "Namespaces : $(kubectl get ns)"
echo "Version de GitLab : $(helm list -n gitlab)"
echo ""
echo "ArgoCD      : https://$VM_IP:8080   (admin / $(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d))"
echo "GitLab      : http://$GITLAB_HOST   (root / $GITLAB_PASSWORD)"
echo "Dépôt       : http://$GITLAB_HOST/$GITLAB_PROJECT"
echo "Application : http://$VM_IP:8085"
