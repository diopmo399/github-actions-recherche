# Sync Deployments — Multi-Project (v3)

Pipeline GitHub Actions qui synchronise automatiquement l'état des déploiements de tous les projets vers un backend centralisé.

## Architecture

```
┌─────────────────┐     ┌───────────────────────┐     ┌──────────────────┐
│  Backend API     │     │  Portail Infonuagique  │     │  GitHub GraphQL   │
│  (DEPLOY_API)    │     │  (PORTAIL_BASE_URL)    │     │  (api.github.com) │
└────────┬────────┘     └───────────┬───────────┘     └────────┬─────────┘
         │                          │                           │
         │ • Projets / Apps         │ • Versions déployées      │ • Tags (batch)
         │ • Squads / Envs          │   (current + previous)    │ • Commits entre
         │ • Cache comparaisons     │                           │   tags (batch)
         │ • Bulk ingest            │                           │
         └──────────┬───────────────┴───────────────────────────┘
                    │
          ┌─────────▼─────────┐
          │  GitHub Actions    │
          │  Runner (GHA)      │
          │                    │
          │  Phase 1: Tags     │ ← 1 appel GraphQL (batch 50 repos)
          │  Phase 2: Portail  │ ← N appels REST (1 par app/env)
          │  Phase 3: Cache    │ ← 1 appel backend (lookup)
          │  Phase 4: Commits  │ ← 1 appel GraphQL (batch 30 paires)
          │  Phase 5: Ingest   │ ← 1 appel backend (bulk POST)
          └────────────────────┘
```

## Flux en 5 phases

| Phase | Source | Action | Appels réseau |
|-------|--------|--------|---------------|
| **1** | GitHub GraphQL | Récupère les tags de tous les repos (dédupliqués, batchés par 50) | 1 par batch |
| **2** | Portail Infonuagique | Récupère current + previous version par app/env (historique réel) | 1 par app/env |
| **3** | Backend API | Lookup cache des comparaisons existantes | 1 |
| **4** | GitHub GraphQL | Récupère les commits entre tags pour les paires non cachées (batchés par 30) | 1 par batch |
| **5** | Backend API | POST bulk ingest du payload final | 1 |

## Performances vs versions précédentes

Exemple : 5 projets, 20 apps, 3 environnements, 15 repos uniques, 60 paires.

| | v1 (REST séquentiel) | v2 (REST parallèle) | **v3 (Full GraphQL)** |
|---|---|---|---|
| Appels tags | 15 REST | 1 GraphQL | **1 GraphQL** |
| Appels compare | 60 REST séquentiels | 60 REST parallèles | **1 GraphQL** |
| Total appels GitHub | ~75 | ~61 | **~2** |
| Temps estimé | ~75s | ~10-15s | **~2-3s** |

## Secrets requis

| Secret | Description | Exemple |
|--------|-------------|---------|
| `GITHUB_TOKEN` | Token GitHub avec scope `repo` | `ghp_xxxxxxxxxxxx` |
| `DEPLOY_API_URL` | URL du backend API | `https://deploy-api.rdapp.com/api/v1` |
| `DEPLOY_API_TOKEN` | Token d'authentification backend | |
| `PORTAIL_BASE_URL` | URL du Portail Infonuagique | `https://portail.rdapp.com` |

## Configuration

Les paramètres de filtrage des tags sont configurables en haut du script `fetch-deployments-multi-project.sh` :

```bash
# Nombre de mois à remonter pour les tags
TAG_MONTHS_AGO=3

# Pattern des tags à inclure (regex POSIX)
TAG_INCLUDE_PATTERN="^v?[0-9]+\\.[0-9]+\\.[0-9]+"

# Patterns à exclure (vide = rien exclure)
TAG_EXCLUDE_PATTERN=""

# Max commits par comparaison
MAX_COMMITS_PER_COMPARE=100

# Max paires par batch GraphQL
GRAPHQL_BATCH_SIZE=30
```

### Exemples de filtrage

| Tag | Include | Résultat |
|-----|---------|----------|
| `v1.2.3` | ✓ | ✓ gardé |
| `v1.2.3-rc.1` | ✓ | ✓ gardé |
| `v2.0.0-build.45` | ✓ | ✓ gardé |
| `release-2024` | ✗ | ✗ exclu |
| `1.0.0-alpha` | ✓ | ✓ gardé |

> Par défaut aucun tag n'est exclu. Pour exclure des patterns, renseigner `TAG_EXCLUDE_PATTERN` (ex: `"-rc|-alpha"`).

## Déclenchement

Le workflow se déclenche de 3 façons :

**Cron** : toutes les 30 minutes.

**Manuel** (`workflow_dispatch`) : avec filtres optionnels.
- `project_id` — slug d'un projet spécifique (vide = tous)
- `environment` — `dev`, `staging`, ou `prod` (vide = tous)

**Webhook** (`repository_dispatch`) : type `deployment-sync-multi-project`.

## Payload généré

Le script produit un fichier `/tmp/deployments-payload.json` avec la structure suivante :

```json
{
  "results": [
    {
      "organisation": "rdapp",
      "environnement": "dev",
      "deployments": [
        {
          "produit": "ecom-frontend",
          "version": "v1.5.0",
          "environnement": "dev",
          "timestamp": "2025-03-01T15:00:00Z",
          "namespace": "ecommerce-dev",
          "tagCommitSha": "abc123...",
          "comparaison": {
            "baseVersion": "v1.4.0",
            "headVersion": "v1.5.0",
            "totalCommits": 12,
            "commits": [
              {
                "sha": "def456...",
                "message": "feat: add checkout flow",
                "author": "dev-name",
                "date": "2025-02-28T10:00:00Z"
              }
            ]
          }
        }
      ]
    }
  ],
  "runId": "12345678",
  "triggeredBy": "schedule",
  "metadata": {
    "totalDeployments": 42,
    "totalComparisons": 38,
    "cachedComparisons": 30,
    "newComparisons": 8
  }
}
```

## Prérequis backend

L'endpoint de cache lookup doit retourner :

```json
{
  "cached": {
    "produit|v1.0.0|v1.1.0": { "totalCommits": 5, "commits": [...] },
  },
  "uncached": [
    { "produit": "app1", "repo": "org/app1", "baseVersion": "v1.1.0", "headVersion": "v1.2.0" }
  ],
  "totalCached": 1
}
```

## Structure des fichiers

```
.github/
├── workflows/
│   └── sync-deployments.yml          # Workflow GitHub Actions
└── scripts/
    └── fetch-deployments-multi-project.sh  # Script principal (v3)
```

## Limites connues

- **GraphQL GitHub** : budget de 5000 points/heure. Avec 50 repos et 100 tags chacun, un batch coûte ~5000 points. Pour de très grandes organisations, prévoir des batches supplémentaires.
- **`history(first: 100)`** : limité à 100 commits par tag. Si l'écart entre deux versions dépasse 100 commits, les plus anciens seront tronqués.
- **`history(since: date)`** : filtre par date de commit, pas par SHA. Dans de rares cas avec des branches mergées, quelques commits hors scope pourraient apparaître.
- **Portail Infonuagique** : si un composant n'a qu'un seul déploiement historique, il n'y aura pas de version précédente et donc pas de comparaison.
