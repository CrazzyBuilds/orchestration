# Fiche — Piste 3 : Kubernetes, l'orchestrateur

> **La question** : Docker lance *un* conteneur sur *une* machine. Qui le
> relance s'il meurt, le déplace si la machine tombe, le met à jour sans
> coupure, et refuse de lancer une image douteuse ?
> **La méthode** : un vrai cluster Kubernetes sur le PC (kind), l'API signée
> de la piste 4 dessus, puis on casse tout, morceau par morceau, sous une
> sonde qui appelle l'API 10 fois par seconde (`outils/sonder.sh`).

---

## 1. L'idée : on décrit l'état voulu, Kubernetes corrige l'écart

On ne dit pas « lance 3 conteneurs », mais « je veux **3 copies, toujours** ».
Des contrôleurs comparent en boucle l'état **demandé** et l'état **réel**, et
corrigent l'écart :

```mermaid
flowchart LR
    Y["k8s/api.yaml<br/>replicas: 3"] -->|kubectl apply| API["API server<br/>(+ etcd : la base)"]
    API --> D["contrôleur Deployment<br/>« il en faut 3 »"]
    D -->|crée / supprime des pods| API
    API --> S["planificateur<br/>« ce pod ira sur tel nœud »"]
    API --> K1["kubelet du nœud 1<br/>lance les conteneurs<br/>(containerd)"]
    API --> K2["kubelet du nœud 2"]
    K1 -->|« voilà ce qui tourne »| API
    K2 -->|« voilà ce qui tourne »| API
```

| Objet | Rôle |
|---|---|
| **Pod** | l'unité lancée : un ou plusieurs conteneurs qui partagent un réseau |
| **Deployment** | « N pods comme ce modèle », et les mises à jour progressives |
| **Service** | une adresse stable devant des pods qui naissent et meurent |
| **Nœud** | une machine (ici, un conteneur Docker) avec un kubelet et containerd |

---

## 2. Le cluster : des conteneurs dans des conteneurs

`kind` (*Kubernetes IN Docker*) crée chaque nœud comme **un conteneur Docker**
(créé en 136 s, 3 nœuds). À l'intérieur d'un nœud :

```text
PID 1   systemd
        containerd          ← le runtime (Docker utilise le même)
        kubelet             ← l'agent Kubernetes du nœud
        containerd-shim → pause, kube-proxy, kindnetd, l'API…
```

```mermaid
flowchart TB
    subgraph PC["ton PC (noyau 7.2.15)"]
        subgraph DK["Docker"]
            subgraph CP["conteneur « control-plane »"]
                A["API server, etcd,<br/>planificateur, contrôleurs"]
            end
            subgraph W1["conteneur « worker »"]
                KL1["kubelet + containerd"] --> P1["pod sysinfo"]
                KL1 --> P2["pod sysinfo"]
            end
            subgraph W2["conteneur « worker2 »"]
                KL2["kubelet + containerd"] --> P3["pod sysinfo"]
            end
        end
    end
```

Tous partagent **le même noyau** (piste 1) : un nœud kind n'est pas une VM,
juste un conteneur assez privilégié pour en lancer d'autres.

---

## 3. Le pod, et le mystère du processus `pause`

Le processus `pause` vu sur Azure au TD4 est là dans chaque pod. En comparant
les namespaces (`/proc/<pid>/ns/*`, comme dans minibox) de `pause` et de l'API :

| namespace | pause | api | partagé ? |
|---|---|---|---|
| net | `4026534864` | `4026534864` | **oui** |
| ipc | `4026534986` | `4026534986` | **oui** |
| uts (hostname) | `4026534985` | `4026534985` | **oui** |
| pid | `4026534987` | `4026534997` | non |
| mnt (fichiers) | `4026534984` | `4026534996` | non |
| cgroup | `4026534308` | `4026534998` | non |

```mermaid
flowchart LR
    subgraph POD["pod sysinfo-…-z4l8h · IP 10.244.2.2 · hostname = nom du pod"]
        PA["pause<br/>752 ko, dort<br/>porte net, ipc, uts"]
        API["api (node)<br/>PID 1 chez lui<br/>fichiers : image Alpine"]
        DBG["sonde (kubectl debug)<br/>fichiers : image busybox"]
    end
    API -.rejoint.-> PA
    DBG -.rejoint.-> PA
```

> [!tip] À retenir
> **`pause` est créé en premier et ne fait rien** : il *tient* les namespaces
> partagés du pod. Les conteneurs viennent s'y greffer, chacun avec ses propres
> fichiers. Un pod = une « machine logique » : une IP, un `localhost`, un
> hostname, plusieurs images. Le conteneur de débogage (busybox) joignait
> l'API sur `localhost:8000`.

**Les limites** du manifeste sont écrites dans le cgroup du conteneur (minibox,
étape 5) : `memory.max = 134217728` (128 Mio), `cpu.max = 50000 100000` (½ CPU).
Et `sysinfo` affiche toujours **14,9 Go** : même leçon que dans minibox.

---

## 4. L'auto-réparation : on casse, il répare

Sonde : 10 appels par seconde via le Service.

| Ce qu'on casse | Ce que fait Kubernetes | Requêtes perdues |
|---|---|---|
| le processus de l'API (`kill -9`) | le **kubelet** le relance dans le même pod, même IP (code 137) | 1 / 120 |
| le processus `pause` | « *Pod sandbox changed* » : tout le pod est recréé, **nouvelle IP** (.2.2 → .2.3) | — |
| un pod (`kubectl delete`) | le **Deployment** en recrée un ; l'ancien sort du Service immédiatement | **0 / 400** |
| un nœud (`docker stop`) | détecté `NotReady` après **46 s**, pod déplacé **20 s** plus tard | 67 / 850 |

```mermaid
sequenceDiagram
    participant W2 as nœud worker2
    participant CP as plan de contrôle
    participant SVC as Service
    Note over W2: t=3 s : docker stop
    Note over CP,SVC: pendant 46 s, le nœud est supposé vivant :<br/>⅓ des requêtes partent vers un pod mort
    CP->>CP: t=49 s : plus de nouvelles du kubelet → NotReady
    CP->>SVC: retire le pod du nœud mort
    CP->>CP: t=69 s : tolérance de 20 s écoulée → pod évincé
    CP->>CP: nouveau pod planifié sur worker
```

> [!warning] Ce que montre la panne de nœud
> Kubernetes ne **voit** pas une panne, il **constate une absence** : il faut
> attendre que le kubelet se taise assez longtemps. Ensuite, par défaut, il
> attend encore **5 minutes** avant de déplacer les pods (réglé à 20 s ici),
> pour ne pas tout déménager à chaque coupure réseau. Et quand worker2 est
> revenu, **les pods ne sont pas revenus** : Kubernetes ne rééquilibre pas.

---

## 5. Mise à jour progressive : le retour des 10 s de `docker stop`

À la première mise à jour, chaque ancien pod restait **`Terminating` 31 s**,
puis finissait en `Error`. C'est le mystère des 10 s de `docker stop` (TD2,
minibox) : l'API est PID 1 sans gestionnaire de `SIGTERM`, le noyau ne lui
transmet pas le signal, et Kubernetes attend son délai de grâce (**30 s**)
avant `SIGKILL`.

**Correction** dans l'API (8 lignes, `chaine-de-confiance` fba78aa) : sur
`SIGTERM`, fermer le serveur et sortir. Nouvelle image construite, scannée et
signée par la CI. `docker stop` : **10 256 ms → 321 ms**.

| Essai | Arrêt d'un pod | Durée de la mise à jour | Requêtes perdues |
|---|---|---|---|
| sans gestionnaire de SIGTERM | ~31 s, puis SIGKILL (`Error`) | 32 s | 0 / 600 |
| avec gestionnaire | < 1 s (`Completed`) | 11 s | **2 / 450** |
| avec gestionnaire + `preStop: sleep 5` | ~5 s | 6 à 11 s | **0 / 400** (×2) |

Pourquoi des pertes en allant **plus vite** ? Quand un pod s'arrête, Kubernetes
fait **deux choses en même temps** : le retirer du Service et lui envoyer
`SIGTERM`. `kube-proxy` met un moment à l'apprendre sur chaque nœud. L'ancienne
API, qui ignorait `SIGTERM`, continuait de répondre ; la nouvelle ferme tout de
suite, et quelques requêtes trouvent porte close.

```mermaid
sequenceDiagram
    participant CP as plan de contrôle
    participant KP as kube-proxy (chaque nœud)
    participant P as pod qui s'arrête
    CP->>KP: retire le pod du Service
    CP->>P: preStop : sleep 5 s
    Note over KP: met à jour ses règles<br/>(quelques centaines de ms)
    Note over P: répond encore aux<br/>requêtes en vol
    CP->>P: SIGTERM
    P->>P: ferme le serveur, exit 0
```

> [!tip] À retenir
> Un arrêt propre en deux temps : **d'abord** ne plus recevoir de trafic
> (`preStop`), **ensuite** s'arrêter (`SIGTERM`). Les deux sondes servent aussi :
> *readiness* = « envoyez-moi du trafic » (le pod neuf n'en reçoit qu'une fois
> prêt), *liveness* = « suis-je vivant » (sinon, redémarrage).

`kubectl rollout undo` revient à la version précédente en une commande.
(Mais le fichier `k8s/api.yaml` ne bouge pas : c'est lui qui fait foi au
prochain `kubectl apply`.)

---

## 6. Le cluster refuse les images non signées (Kyverno)

Dans la piste 4, `scripts/verifier.sh` vérifiait la signature… si on pensait à
le lancer. Ici, c'est **le cluster** qui vérifie, pour tout le monde :

```mermaid
sequenceDiagram
    participant U as kubectl run
    participant API as API server
    participant K as Kyverno (webhook d'admission)
    participant R as GHCR + Rekor
    U->>API: crée un pod (image:tag)
    API->>K: puis-je l'accepter ?
    K->>R: digest du tag, signature, certificat, journal
    alt signée par publication.yml@main
        K-->>API: oui, et remplace le tag par le digest
        API-->>U: pod créé
    else sinon
        K-->>API: non
        API-->>U: denied the request
    end
```

La règle (`k8s/politique-signature.yaml`, une `ImageValidatingPolicy`) :
dans le namespace `default`, toute image doit être signée par l'identité
`…/chaine-de-confiance/.github/workflows/publication.yml@refs/heads/main`.

| Image demandée | Signée ? | Résultat |
|---|---|---|
| `ghcr.io/crazzybuilds/chaine-de-confiance:latest` | par ta CI | ✅ acceptée, enregistrée en `…:latest@sha256:ea6d…` |
| `crazzybuilds/sysinfo-api:0.0.2` (l'image du TP) | non | ❌ refusée |
| `cgr.dev/chainguard/static` | oui, par la CI de Chainguard | ❌ refusée |
| `ghcr.io/kyverno/kyverno` | provenance signée par le générateur SLSA | ❌ refusée |
| ta propre image, mais politique exigeant `@refs/heads/dev` | par ta CI, sur main | ❌ refusée |

Avant d'installer Kyverno, on a vérifié **sa** provenance avec cosign. Elle est
signée par un *workflow réutilisable* (`slsa-framework/slsa-github-generator`),
pas par un workflow de Kyverno : il faut vérifier l'identité **et** le dépôt
source (`--certificate-github-workflow-repository kyverno/kyverno`). Le chart
tire l'image de `reg.kyverno.io` et non de `ghcr.io` : même digest, donc même
contenu.

### Et si Kyverno tombe ?

| Situation | Résultat |
|---|---|
| nœud de Kyverno gelé (`docker pause`) : vraie panne | ❌ refus après 11 s : `failed calling webhook` (*fail-closed*) |
| Kyverno arrêté proprement (0 réplica) | ⚠️ ses webhooks avaient disparu : **l'image non signée a été acceptée** |

**Pourquoi** : c'est voulu, et écrit dans le code de Kyverno (v1.19.2). À
l'arrêt, son serveur de webhooks appelle `cleanup()`, qui **supprime toutes
ses configurations de webhooks** si Kyverno « s'en va » :

```go
// pkg/utils/runtime/utils.go : « s'en va » =
deployment introuvable, ou en cours de suppression, ou Spec.Replicas == 0
```

L'idée : avec `failurePolicy: Fail`, des webhooks sans serveur derrière
bloqueraient **tout** le cluster ; Kyverno se retire donc proprement quand on le
désinstalle ou qu'on le met à 0. Un plantage ou un nœud gelé ne remplit aucune
de ces conditions : les webhooks restent, et tout est refusé.

> [!warning] À retenir
> Une barrière n'est solide que si on ne peut pas la débrancher. Ici, quiconque
> a le droit de modifier le Deployment de Kyverno (le mettre à 0 réplica) coupe
> le contrôle, sans rien casser de visible. En production : droits stricts sur
> le namespace `kyverno`, plusieurs réplicas, et une alerte si les webhooks
> disparaissent.

---

## 7. Les pièges rencontrés

| Symptôme | Cause | Leçon |
|---|---|---|
| un tiers des requêtes échouent ~46 s après la panne d'un nœud | le plan de contrôle attend le silence du kubelet avant de conclure | une panne se constate, elle ne se voit pas |
| les pods ne reviennent pas sur worker2 après son retour | pas de rééquilibrage automatique | il faut un *descheduler*, ou des règles de répartition |
| les anciens pods restent `Terminating` 30 s | API PID 1 sans gestionnaire de `SIGTERM` | même cause que les 10 s de `docker stop` |
| des requêtes perdues une fois l'arrêt rendu rapide | retrait du Service et `SIGTERM` en même temps | `preStop: sleep` |
| tests jest et sonde en échec par moments | machine chargée (load 9) : un appel à `sysinfo` prenait 4 s | un délai trop court fait passer une lenteur pour une panne |
| `kyverno.io/v1 ClusterPolicy is deprecated` | Kyverno 1.19 passe aux politiques CEL | `ImageValidatingPolicy` |
| `kubectl rollout undo` : *last-applied-configuration* | le retour arrière contourne le fichier YAML | le fichier reste la source de vérité |
| `grep pid` sur le JSON de `crictl inspect` donne PID 1 | le premier « pid » du JSON n'est pas le bon | `-o go-template --template '{{.info.pid}}'` |

---

## 8. Reproduire

```sh
./demarrer.sh                         # cluster, API, Kyverno, politique (~5 min)
curl 127.0.0.1:8080/api/v1/sysinfo
outils/sonder.sh 30                   # disponibilité pendant qu'on casse des choses
kubectl delete pod <un pod sysinfo>   # ou : docker stop orchestration-worker2
kubectl run test --image=crazzybuilds/sysinfo-api:0.0.2   # refusée
kind delete cluster --name orchestration
```

Outils : `kind` 0.33, `kubectl` 1.37, `helm` 4.3, Kyverno 1.19.2 (chart 3.9.2).

---

## 9. Questions pour vérifier

<details><summary>1. Quelle différence entre « lancer 3 conteneurs » et « replicas: 3 » ?</summary>
La première est une action, faite une fois. La seconde est un état voulu : des contrôleurs comparent sans cesse ce qui tourne à ce qui est demandé, et recréent ce qui manque.
</details>

<details><summary>2. À quoi sert le processus `pause` ?</summary>
Il est créé en premier et tient les namespaces partagés du pod (réseau, IPC, hostname). Les conteneurs du pod viennent s'y greffer. Si on le tue, le pod perd ses namespaces et est entièrement recréé, avec une nouvelle IP.
</details>

<details><summary>3. Deux conteneurs d'un même pod voient-ils les mêmes fichiers ?</summary>
Non : chacun a son namespace mount, et donc le système de fichiers de sa propre image. Ils partagent le réseau (localhost), le hostname et l'IPC. On peut partager des fichiers avec un volume commun.
</details>

<details><summary>4. Le processus de l'API meurt : qui le relance, et où ?</summary>
Le kubelet du nœud, dans le même pod (même IP, même nom), en augmentant le compteur de redémarrages. Le pod, lui, n'a pas changé.
</details>

<details><summary>5. Pourquoi faut-il ~1 minute pour réagir à la panne d'un nœud ?</summary>
Kubernetes ne voit pas la panne : il constate que le kubelet ne donne plus de nouvelles, et attend un délai avant de déclarer le nœud NotReady. Puis il attend la tolérance des pods (5 min par défaut, 20 s ici) avant de les déplacer, pour ne pas réagir à une coupure brève.
</details>

<details><summary>6. Pourquoi les anciens pods mettaient-ils 30 s à s'arrêter ?</summary>
L'API est PID 1 sans gestionnaire de SIGTERM : le noyau ne lui transmet pas le signal. Kubernetes attend la fin du délai de grâce (30 s) puis envoie SIGKILL. C'est la même chose que les 10 s de docker stop.
</details>

<details><summary>7. Pourquoi l'arrêt rapide a-t-il fait perdre des requêtes, et comment les éviter ?</summary>
Le retrait du Service et SIGTERM partent en même temps ; kube-proxy met un moment à mettre à jour ses règles. Un preStop (sleep de quelques secondes) laisse le temps au trafic de se détourner avant l'arrêt.
</details>

<details><summary>8. Quelle différence entre readiness et liveness ?</summary>
Readiness : « puis-je recevoir du trafic ? » ; sinon le pod est retiré du Service, sans être redémarré. Liveness : « suis-je encore vivant ? » ; sinon le conteneur est redémarré.
</details>

<details><summary>9. L'image de Chainguard est signée : pourquoi est-elle refusée ?</summary>
La règle n'exige pas « une signature », mais une signature par l'identité de ta CI (publication.yml, sur main). Chainguard a signé avec l'identité de sa propre CI.
</details>

<details><summary>10. Que se passe-t-il si Kyverno ne répond plus ?</summary>
En vraie panne, l'API server ne peut pas obtenir de réponse et refuse le pod (failurePolicy: Fail). Mais mis à 0 réplica, Kyverno retire lui-même ses webhooks (c'est dans son code, pour ne pas bloquer le cluster) et l'image non signée est passée : il faut protéger Kyverno lui-même.
</details>
