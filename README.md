# projet-gke : application full-stack sur GKE avec CI/CD GitOps

Déploiement d'une application d'authentification (Vue.js + API Node.js + MongoDB) sur **Google Kubernetes Engine (Autopilot)**, avec une chaîne **CI/CD GitOps** : GitHub Actions construit les images et met à jour les manifests, **Argo CD** les déploie automatiquement.

Projet final de la formation Kubernetes (v1.37) de Dyma.

> Le cluster a été supprimé après le projet pour éviter les coûts. Ce dépôt contient tout le nécessaire pour le redéployer (voir [Redéployer](#redéployer)).

## Architecture

```mermaid
flowchart LR
    user([Utilisateur]) -->|HTTPS| gw[Gateway API<br/>L7 global + TLS managé]
    gw -->|/| front[frontend<br/>Vue.js + nginx]
    gw -->|/api| api[api<br/>Node.js / Express]
    api --> mongo[(MongoDB<br/>replica set - Helm)]
    cron[CronJob backup] -->|mongodump| mongo
    cron -->|Workload Identity| gcs[(Cloud Storage)]
    gmp[Managed Prometheus] -.->|scrape| mongo
```

```mermaid
flowchart LR
    dev([git push code/]) --> gha[GitHub Actions]
    gha -->|build + push| hub[(Docker Hub)]
    gha -->|commit tag d'image| repo[infra/k8s]
    repo -->|surveille| argo[Argo CD]
    argo -->|sync| gke[Cluster GKE]
    hub -->|pull| gke
```

## Stack

| Domaine | Outils |
|---|---|
| Application | Vue 3 + TypeScript (Vite), Node.js / Express, JWT (RS256) |
| Cluster | GKE Autopilot (europe-west1) |
| Exposition | Gateway API (`gke-l7-global-external-managed`), IP statique, certificat Google managé, redirection HTTP → HTTPS |
| Données | MongoDB en replica set (chart Helm Bitnami), disques `premium-rwo` |
| Sauvegardes | CronJob `mongodump` vers Cloud Storage, authentification par **Workload Identity** (aucune clé de service account) ; Job de restauration |
| Observabilité | Google Managed Prometheus (`PodMonitoring` sur l'exporter MongoDB) |
| CI/CD | GitHub Actions (build matriciel des images, mise à jour des tags), Argo CD (sync automatique, self-heal, prune) |

## Structure du dépôt

```
.
├── code/
│   ├── frontend/          # app Vue.js + Dockerfile (build multi-stage → nginx)
│   └── node/              # API Express + Dockerfile
├── infra/
│   ├── k8s/               # manifests surveillés par Argo CD (+ application.yaml)
│   ├── helm/              # values du chart MongoDB
│   └── image/             # Dockerfile de l'image de backup (gcloud + mongo tools)
└── .github/workflows/
    ├── main.yml               # CI : build du frontend à chaque push
    └── docker-hub-infra.yaml  # CD : images Docker + mise à jour de infra/k8s
```

## Pipeline CI/CD

1. Un push sur `main` qui modifie `code/` déclenche `docker-hub-infra.yaml`.
2. Le job `build_and_push` construit et pousse les deux images en parallèle (matrice), taguées avec le hash du commit : `frontend-<sha>` et `node-<sha>`.
3. Le job `update_k8s` remplace les tags dans `infra/k8s/*-deployment.yaml` et pousse le commit avec le `GITHUB_TOKEN`. Un push fait avec ce jeton ne relance pas les workflows, donc pas de boucle.
4. Argo CD détecte le commit et synchronise le cluster.

Choix d'un **mono-repo** (`code/` + `infra/`) plutôt que deux dépôts séparés : pas besoin de deploy key SSH, et le filtre `paths: code/**` évite de reconstruire les images quand seule l'infra change.

## Points techniques notables

- **Workload Identity Federation** : le ServiceAccount Kubernetes `cronjob-mongodb` reçoit directement le rôle `storage.objectAdmin` sur le bucket. Aucune clé JSON n'est créée ni stockée.
- **Contraintes Autopilot** : les ressources des Deployments sont alignées sur ce qu'impose Autopilot (mémoire request = limit, `ephemeral-storage`), sinon Argo CD reste `OutOfSync`. L'arbitre MongoDB a besoin de plus de 50Mi d'ephemeral-storage pour ne pas être expulsé.
- **Health check du load balancer** : `HealthCheckPolicy` GKE pour que la Gateway vérifie l'API sur `/api/user/current`.
- **Restauration** : `mongorestore --nsExclude 'admin.*' --nsExclude 'config.*'` pour ne pas restaurer les bases internes de MongoDB.

## Redéployer

Prérequis : `gcloud`, `kubectl`, `helm`, un projet GCP avec facturation.

```bash
PROJECT=<id-du-projet>
gcloud config set project $PROJECT
gcloud services enable container.googleapis.com compute.googleapis.com storage.googleapis.com monitoring.googleapis.com

# Cluster + Gateway API
gcloud container clusters create-auto dyma0 --location=europe-west1
gcloud container clusters update dyma0 --location=europe-west1 --gateway-api=standard
gcloud container clusters get-credentials dyma0 --location=europe-west1

# IP statique + certificat managé (domaine <IP>.sslip.io)
gcloud compute addresses create gateway-ip --global
IP=$(gcloud compute addresses describe gateway-ip --global --format="value(address)")
gcloud compute ssl-certificates create managed-cert --domains=$IP.sslip.io --global

# Bucket de backup + accès Workload Identity
NUM=$(gcloud projects describe $PROJECT --format="value(projectNumber)")
gcloud storage buckets create gs://backup-mongodb-$PROJECT --location=europe-west1
gcloud storage buckets add-iam-policy-binding gs://backup-mongodb-$PROJECT --role=roles/storage.objectAdmin \
  --member="principal://iam.googleapis.com/projects/$NUM/locations/global/workloadIdentityPools/$PROJECT.svc.id.goog/subject/ns/default/sa/cronjob-mongodb"

# Secrets + MongoDB
kubectl create secret docker-registry docker-hub-secret --docker-server=https://index.docker.io/v1/ \
  --docker-username=<user> --docker-password=<token>
bash infra/k8s/jwt-secret.sh
helm install mongodb bitnami/mongodb -f infra/helm/mongodb.yaml

# Argo CD + application
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl apply -f infra/k8s/application.yaml
```

Penser à mettre à jour le nom du bucket (`BUCKET`) dans `infra/k8s/backup-cronjob.yaml` et `infra/k8s/mongo-restore.yaml`.
