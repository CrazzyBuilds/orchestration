# orchestration

Un cluster Kubernetes local (kind, 3 nœuds) qui fait tourner l'API `sysinfo`
du TP « Programmer le Cloud », dans sa version signée
([chaine-de-confiance](https://github.com/CrazzyBuilds/chaine-de-confiance)).
On y casse tout, sous une sonde de disponibilité, pour voir comment
Kubernetes répare, et le cluster refuse les images qui ne sont pas signées par
la CI.

Explications, mesures et pièges rencontrés : **[FICHE.md](FICHE.md)**.

| Fichier | Rôle |
|---|---|
| `kind.yaml` | le cluster : 1 plan de contrôle, 2 nœuds, port 8080 de l'hôte → NodePort 30080 |
| `k8s/api.yaml` | Deployment (3 réplicas, image par digest, limites, sondes, `preStop`) et Service |
| `k8s/kyverno-values.yaml` | Kyverno réduit au contrôleur d'admission |
| `k8s/politique-signature.yaml` | n'accepter que les images signées par la CI de chaine-de-confiance |
| `outils/sonder.sh` | appelle l'API 10 fois par seconde et compte les échecs |
| `demarrer.sh` | recrée tout |

```sh
./demarrer.sh
curl 127.0.0.1:8080/api/v1/sysinfo
outils/sonder.sh 30
kind delete cluster --name orchestration
```

Mettre le cluster en pause sans rien perdre (ses nœuds sont des conteneurs
Docker), puis le relancer :

```sh
docker stop orchestration-control-plane orchestration-worker orchestration-worker2
docker start orchestration-control-plane orchestration-worker orchestration-worker2
```

Outils : Docker, `kind`, `kubectl`, `helm`.
