#!/usr/bin/env bash
# ════════════════════════════════════════════════════════════
# fetch-deployments-multi-project.sh (v3 — Full GraphQL)
#
# Zéro appel REST GitHub. Tout passe par GraphQL + Portail + Cache.
#
# Flux :
#   Phase 1 : GraphQL batch → tags (+ dates, SHA) de tous les repos
#   Phase 2 : Portail       → current + previous version par app/env
#   Phase 3 : Backend       → cache lookup des comparaisons existantes
#   Phase 4 : GraphQL batch → commits entre les deux tags (non cachés)
#   Phase 5 : Assemblage    → payload final groupé par environnement
#
# Variables d'env requises :
#   GITHUB_TOKEN         Token GitHub (scope repo)
#   BACKEND_URL          URL du backend
#   PORTAIL_BASE_URL     URL du Portail Infonuagique
#   DEPLOY_API_TOKEN     Token d'auth pour le backend
#   ENV_FILTER           (optionnel) Filtrer sur un environnement
# ════════════════════════════════════════════════════════════

set -euo pipefail

GH_GRAPHQL="https://api.github.com/graphql"
AUTH_HEADER="Authorization: bearer ${GITHUB_TOKEN}"

ENVIRONMENTS=("dev" "staging" "prod")

# ── Configuration des tags ─────────────────────────────────

# Nombre de mois à remonter pour les tags
TAG_MONTHS_AGO=3

# Pattern des tags à inclure (regex POSIX, jq test())
# "^v?[0-9]+\\.[0-9]+\\.[0-9]+" → semver avec ou sans préfixe v
TAG_INCLUDE_PATTERN="^v?[0-9]+\\.[0-9]+\\.[0-9]+"

# Patterns à exclure (séparés par |)
# "" = rien à exclure
TAG_EXCLUDE_PATTERN=""

# Max commits à récupérer par comparaison
MAX_COMMITS_PER_COMPARE=100

# Max de paires par batch GraphQL (limite complexité)
GRAPHQL_BATCH_SIZE=30

# ── Filtrage environnement ─────────────────────────────────

if [ -n "${ENV_FILTER:-}" ]; then
  ENVIRONMENTS=("$ENV_FILTER")
  echo "Filtrage sur environnement: $ENV_FILTER"
fi

# ── Validation ─────────────────────────────────────────────

for VAR in GITHUB_TOKEN BACKEND_URL; do
  if [ -z "${!VAR:-}" ]; then
    echo "::error::Variable $VAR non définie"
    exit 1
  fi
done

if [ -z "${PORTAIL_BASE_URL:-}" ]; then
  echo "⚠️  PORTAIL_BASE_URL non défini"
fi

# ── Fonctions utilitaires ──────────────────────────────────

extract_repo_from_url() {
  local repo_url="$1"
  if [[ "$repo_url" =~ github\.com[:/]([^/]+)/([^/.]+) ]]; then
    echo "${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  else
    echo ""
  fi
}

graphql_call() {
  local payload="$1"
  local response attempt=1 max_retries=3

  while [ $attempt -le $max_retries ]; do
    response=$(curl -sf \
      -X POST \
      -H "$AUTH_HEADER" \
      -H "Content-Type: application/json" \
      -d "$payload" \
      "$GH_GRAPHQL" 2>/dev/null) && break

    echo "    ⚠ GraphQL retry $attempt/$max_retries" >&2
    attempt=$((attempt + 1))
    sleep $((attempt * 2))
  done

  if [ -z "${response:-}" ]; then
    echo "{}" >&2
    echo '{"data":{}}'
    return 1
  fi

  if echo "$response" | jq -e 'has("errors")' > /dev/null 2>&1; then
    echo "    ⚠ GraphQL errors:" >&2
    echo "$response" | jq -r '.errors[]?.message' 2>/dev/null | head -5 >&2
  fi

  echo "$response"
}

# ════════════════════════════════════════════════════════════
# PHASE 1 : GraphQL — Batch fetch des tags
# ════════════════════════════════════════════════════════════

fetch_all_tags_graphql() {
  local applications="$1"
  local app_count
  app_count=$(echo "$applications" | jq 'length')

  echo "::group::Phase 1 — GraphQL: Récupération des tags"

  # Collecter les repos uniques
  declare -A REPO_MAP
  local alias_index=0
  local repos_json="[]"

  for i in $(seq 0 $((app_count - 1))); do
    local repo_url
    repo_url=$(echo "$applications" | jq -r ".[$i].repo")
    local owner_repo
    owner_repo=$(extract_repo_from_url "$repo_url")

    [ -z "$owner_repo" ] && continue

    if [ -z "${REPO_MAP[$owner_repo]:-}" ]; then
      REPO_MAP[$owner_repo]="repo_${alias_index}"
      repos_json=$(echo "$repos_json" | jq \
        --arg or "$owner_repo" \
        --arg alias "repo_${alias_index}" \
        '. + [{"owner_repo": $or, "alias": $alias}]')
      alias_index=$((alias_index + 1))
    fi
  done

  local unique_repos
  unique_repos=$(echo "$repos_json" | jq 'length')
  echo "  Repos uniques: $unique_repos"

  if [ "$unique_repos" -eq 0 ]; then
    echo "{}" > /tmp/tags_by_repo.json
    echo "::endgroup::"
    return
  fi

  local batch_size=50
  local total_batches=$(( (unique_repos + batch_size - 1) / batch_size ))
  local since_date
  since_date=$(date -u -d "${TAG_MONTHS_AGO} months ago" +%Y-%m-%dT%H:%M:%SZ)

  echo "  Filtre date: depuis $since_date"
  echo "  Include pattern: ${TAG_INCLUDE_PATTERN:-.*}"
  echo "  Exclude pattern: ${TAG_EXCLUDE_PATTERN:-(aucun)}"

  echo "{}" > /tmp/tags_by_repo.json

  for batch in $(seq 0 $((total_batches - 1))); do
    local start=$((batch * batch_size))
    local end=$((start + batch_size))
    [ "$end" -gt "$unique_repos" ] && end=$unique_repos

    echo "  Batch $((batch + 1))/$total_batches (repos $start-$((end - 1)))"

    # Construire la requête GraphQL
    local query="query {"
    for idx in $(seq "$start" $((end - 1))); do
      local repo_info
      repo_info=$(echo "$repos_json" | jq ".[$idx]")
      local owner_repo alias owner repo_name
      owner_repo=$(echo "$repo_info" | jq -r '.owner_repo')
      alias=$(echo "$repo_info" | jq -r '.alias')
      owner=$(echo "$owner_repo" | cut -d'/' -f1)
      repo_name=$(echo "$owner_repo" | cut -d'/' -f2)

      query+="
  ${alias}: repository(owner: \"${owner}\", name: \"${repo_name}\") {
    refs(refPrefix: \"refs/tags/\", last: 100, orderBy: {field: TAG_COMMIT_DATE, direction: DESC}) {
      nodes {
        name
        target {
          oid
          ... on Tag {
            tagger { date }
            target {
              oid
              ... on Commit {
                committedDate
                author { name }
              }
            }
          }
          ... on Commit {
            committedDate
            author { name }
          }
        }
      }
    }
  }"
    done
    query+="
}"

    local payload
    payload=$(jq -n --arg q "$query" '{query: $q}')

    local response
    response=$(graphql_call "$payload")

    # Extraire et filtrer les tags par repo
    for idx in $(seq "$start" $((end - 1))); do
      local repo_info
      repo_info=$(echo "$repos_json" | jq ".[$idx]")
      local owner_repo alias
      owner_repo=$(echo "$repo_info" | jq -r '.owner_repo')
      alias=$(echo "$repo_info" | jq -r '.alias')

      # Extraire les tags bruts
      local tags_raw
      tags_raw=$(echo "$response" | jq --arg a "$alias" '
        .data[$a].refs.nodes // [] | [.[] | {
          name: .name,
          sha: (.target.target.oid // .target.oid),
          date: (.target.tagger.date // .target.committedDate // .target.target.committedDate),
          author: (.target.target.author.name // .target.author.name // "")
        }]
      ')

      # Filtrer par date
      local tags_dated
      tags_dated=$(echo "$tags_raw" | jq --arg since "$since_date" '
        [.[] | select(.date != null and .date >= $since)]
      ')

      # Filtrer par include pattern
      local tags_included
      if [ -n "$TAG_INCLUDE_PATTERN" ]; then
        tags_included=$(echo "$tags_dated" | jq --arg p "$TAG_INCLUDE_PATTERN" '
          [.[] | select(.name | test($p))]
        ')
      else
        tags_included="$tags_dated"
      fi

      # Filtrer par exclude pattern
      local tags_clean
      if [ -n "$TAG_EXCLUDE_PATTERN" ]; then
        tags_clean=$(echo "$tags_included" | jq --arg p "$TAG_EXCLUDE_PATTERN" '
          [.[] | select(.name | test($p) | not)]
        ')
      else
        tags_clean="$tags_included"
      fi

      local total_raw filtered_count
      total_raw=$(echo "$tags_raw" | jq 'length')
      filtered_count=$(echo "$tags_clean" | jq 'length')

      jq --arg repo "$owner_repo" \
         --argjson tags "$tags_clean" \
         '. + {($repo): $tags}' /tmp/tags_by_repo.json > /tmp/tags_by_repo_tmp.json
      mv /tmp/tags_by_repo_tmp.json /tmp/tags_by_repo.json

      echo "    ✓ $owner_repo: $filtered_count tags (sur $total_raw)"
    done
  done

  echo "::endgroup::"
}

# ════════════════════════════════════════════════════════════
# PHASE 2 : Portail — Versions déployées (current + previous)
# ════════════════════════════════════════════════════════════

fetch_deployments_from_portail() {
  local app_id="$1"
  local environment="$2"
  local portail_org_name="$3"
  local portail_env_name="$4"

  if [ -z "$portail_org_name" ] || [ "$portail_org_name" = "null" ]; then
    echo "[]"
    return
  fi

  if [ -z "${PORTAIL_BASE_URL:-}" ]; then
    echo "[]"
    return
  fi

  local env_param="${portail_env_name:-$environment}"
  local portail_url="${PORTAIL_BASE_URL}/deploiement-service/deploiements/search"

  local response
  response=$(curl -sf -G \
    --data-urlencode "platform=paas" \
    --data-urlencode "squad=${portail_org_name}" \
    --data-urlencode "environment=${env_param}" \
    "${portail_url}" 2>/dev/null) || {
    echo "[]"
    return
  }

  echo "$response" | jq --arg comp "$app_id" '[.[] | select(.component == $comp)]'
}

get_deployed_versions() {
  local app_id="$1"
  local environment="$2"
  local portail_org_name="$3"
  local portail_env_name="$4"

  local deployments
  deployments=$(fetch_deployments_from_portail "$app_id" "$environment" "$portail_org_name" "$portail_env_name")

  local count
  count=$(echo "$deployments" | jq 'length')

  if [ "$count" -eq 0 ]; then
    echo '{"current":"","previous":""}'
    return
  fi

  # Trier par timestamp, dédupliquer les versions consécutives identiques
  local versions
  versions=$(echo "$deployments" | jq '
    sort_by(.timestamp)
    | [.[].version]
    | reduce .[] as $v ([]; if length == 0 or .[-1] != $v then . + [$v] else . end)
  ')

  local current previous
  current=$(echo "$versions" | jq -r '.[-1] // ""')
  previous=$(echo "$versions" | jq -r '.[-2] // ""')

  jq -n --arg c "$current" --arg p "$previous" '{current: $c, previous: $p}'
}

# ════════════════════════════════════════════════════════════
# PHASE 4 : GraphQL — Batch fetch des commits entre tags
# ════════════════════════════════════════════════════════════

fetch_commits_graphql() {
  local uncached_file="$1"

  echo "::group::Phase 4 — GraphQL: Commits entre tags"

  local count
  count=$(jq 'length' "$uncached_file")

  if [ "$count" -eq 0 ]; then
    echo "  → Aucune paire à comparer"
    echo "{}" > /tmp/graphql_comparisons.json
    echo "::endgroup::"
    return
  fi

  echo "  $count paires à récupérer"

  local total_batches=$(( (count + GRAPHQL_BATCH_SIZE - 1) / GRAPHQL_BATCH_SIZE ))

  echo "{}" > /tmp/graphql_comparisons.json

  for batch in $(seq 0 $((total_batches - 1))); do
    local start=$((batch * GRAPHQL_BATCH_SIZE))
    local end=$((start + GRAPHQL_BATCH_SIZE))
    [ "$end" -gt "$count" ] && end=$count

    echo "  Batch $((batch + 1))/$total_batches (paires $start-$((end - 1)))"

    # ── Construire la requête ──
    # Pour chaque paire on a besoin de :
    #   - head tag → history(since: baseTagDate) pour les commits
    #   - base tag → juste la date du commit pour le since
    #
    # Stratégie : on utilise la date du base tag stockée dans tags_by_repo.json
    # pour le paramètre since, et on récupère history sur le head tag.

    local query="query {"

    for idx in $(seq "$start" $((end - 1))); do
      local pair
      pair=$(jq ".[$idx]" "$uncached_file")
      local repo owner repo_name base_version head_version base_date
      repo=$(echo "$pair" | jq -r '.repo')
      base_version=$(echo "$pair" | jq -r '.baseVersion')
      head_version=$(echo "$pair" | jq -r '.headVersion')
      owner=$(echo "$repo" | cut -d'/' -f1)
      repo_name=$(echo "$repo" | cut -d'/' -f2)

      # Récupérer la date du base tag depuis le cache Phase 1
      base_date=$(jq -r --arg r "$repo" --arg t "$base_version" \
        '.[$r] // [] | .[] | select(.name == $t) | .date // ""' /tmp/tags_by_repo.json)

      if [ -z "$base_date" ]; then
        echo "    ⚠ Pas de date pour $repo@$base_version, skip"
        continue
      fi

      local alias="pair_${idx}"

      query+="
  ${alias}: repository(owner: \"${owner}\", name: \"${repo_name}\") {
    ref(qualifiedName: \"refs/tags/${head_version}\") {
      target {
        ... on Commit {
          oid
          history(since: \"${base_date}\", first: ${MAX_COMMITS_PER_COMPARE}) {
            totalCount
            nodes {
              oid
              message
              committedDate
              author { name }
            }
          }
        }
        ... on Tag {
          target {
            ... on Commit {
              oid
              history(since: \"${base_date}\", first: ${MAX_COMMITS_PER_COMPARE}) {
                totalCount
                nodes {
                  oid
                  message
                  committedDate
                  author { name }
                }
              }
            }
          }
        }
      }
    }
  }"
    done

    query+="
}"

    local payload
    payload=$(jq -n --arg q "$query" '{query: $q}')

    local response
    response=$(graphql_call "$payload")

    # ── Extraire les résultats ──

    for idx in $(seq "$start" $((end - 1))); do
      local pair
      pair=$(jq ".[$idx]" "$uncached_file")
      local produit base_version head_version
      produit=$(echo "$pair" | jq -r '.produit')
      base_version=$(echo "$pair" | jq -r '.baseVersion')
      head_version=$(echo "$pair" | jq -r '.headVersion')

      local alias="pair_${idx}"
      local key="${produit}|${base_version}|${head_version}"

      # Extraire history (annotated tag ou lightweight)
      local history
      history=$(echo "$response" | jq --arg a "$alias" '
        .data[$a].ref.target.history
        // .data[$a].ref.target.target.history
        // null
      ')

      if [ "$history" = "null" ] || [ -z "$history" ]; then
        echo "    ⚠ Pas de commits pour $produit: $base_version → $head_version"
        continue
      fi

      # Formater la comparaison
      local comparison
      comparison=$(echo "$history" | jq '{
        totalCommits: .totalCount,
        commits: [.nodes[]? | {
          sha: .oid,
          message: (.message | split("\n")[0]),
          author: .author.name,
          date: .committedDate
        }]
      }')

      local commit_count
      commit_count=$(echo "$comparison" | jq '.totalCommits')

      jq --arg k "$key" --argjson v "$comparison" \
        '. + {($k): $v}' /tmp/graphql_comparisons.json > /tmp/graphql_comparisons_tmp.json
      mv /tmp/graphql_comparisons_tmp.json /tmp/graphql_comparisons.json

      echo "    ✓ $produit: $base_version → $head_version ($commit_count commits)"
    done
  done

  echo "::endgroup::"
}

# ════════════════════════════════════════════════════════════
# MAIN
# ════════════════════════════════════════════════════════════

echo "::group::Fetching Deployments (v3 — Full GraphQL)"
echo "GitHub GraphQL: ${GH_GRAPHQL}"
echo "Backend API:    ${BACKEND_URL}"
echo "Portail:        ${PORTAIL_BASE_URL:-N/A}"
echo "REST calls:     0 (tout en GraphQL)"

APPLICATIONS=$(cat /tmp/applications_with_repos.json)
APP_COUNT=$(echo "$APPLICATIONS" | jq 'length')
echo "Applications: $APP_COUNT"
echo "::endgroup::"

# ── Phase 1 : GraphQL — Tags ──

fetch_all_tags_graphql "$APPLICATIONS"

# ── Phase 2 : Portail — Versions déployées ──

echo "::group::Phase 2 — Portail: Versions déployées"

echo "[]" > /tmp/comparison_pairs.json
echo "[]" > /tmp/all_deployments_info.json
TOTAL_DEPLOYMENTS=0

for ENV in "${ENVIRONMENTS[@]}"; do
  echo ""
  echo "━━━ Environnement: $ENV ━━━"

  for i in $(seq 0 $((APP_COUNT - 1))); do
    APPLICATION=$(echo "$APPLICATIONS" | jq ".[$i]")
    APP_ID=$(echo "$APPLICATION" | jq -r '.id // .key')
    APP_NAME=$(echo "$APPLICATION" | jq -r '.name')
    REPO_URL=$(echo "$APPLICATION" | jq -r '.repo')
    SQUAD_KEY=$(echo "$APPLICATION" | jq -r '.squadKey // ""')
    PROJECT=$(echo "$APPLICATION" | jq '.project')
    PROJECT_ID=$(echo "$PROJECT" | jq -r '.id // .slug')
    PROJECT_NAME=$(echo "$PROJECT" | jq -r '.name')

    OWNER_REPO=$(extract_repo_from_url "$REPO_URL")
    [ -z "$OWNER_REPO" ] && continue

    TAG_COUNT=$(jq --arg r "$OWNER_REPO" '.[$r] // [] | length' /tmp/tags_by_repo.json)
    [ "$TAG_COUNT" -eq 0 ] && continue

    PORTAIL_ORG_NAME=""
    if [ -n "$SQUAD_KEY" ] && [ "$SQUAD_KEY" != "null" ]; then
      PORTAIL_ORG_NAME=$(echo "$PROJECT" | jq -r --arg sk "$SQUAD_KEY" \
        '.squads[]? | select(.key == $sk) | .portailOrgName // ""')
    fi

    PORTAIL_ENV_NAME=$(echo "$PROJECT" | jq -r --arg env "$ENV" \
      '.environments[]? | select(.key == $env) | .portailEnvName // ""')

    VERSIONS_JSON=$(get_deployed_versions "$APP_ID" "$ENV" "$PORTAIL_ORG_NAME" "$PORTAIL_ENV_NAME")
    CURRENT_VERSION=$(echo "$VERSIONS_JSON" | jq -r '.current')
    PREVIOUS_VERSION=$(echo "$VERSIONS_JSON" | jq -r '.previous')

    [ -z "$CURRENT_VERSION" ] && continue

    echo "  → $PROJECT_NAME / $APP_NAME [$ENV]: $CURRENT_VERSION (prev: ${PREVIOUS_VERSION:-N/A})"

    TAG_COMMIT_SHA=$(jq -r --arg r "$OWNER_REPO" --arg t "$CURRENT_VERSION" \
      '.[$r] // [] | .[] | select(.name == $t) | .sha // ""' /tmp/tags_by_repo.json)

    # Ajouter la paire de comparaison
    if [ -n "$PREVIOUS_VERSION" ]; then
      PAIR=$(jq -n \
        --arg produit "$APP_ID" \
        --arg repo "$OWNER_REPO" \
        --arg base "$PREVIOUS_VERSION" \
        --arg head "$CURRENT_VERSION" \
        '{produit: $produit, repo: $repo, baseVersion: $base, headVersion: $head}')

      jq --argjson pair "$PAIR" '. + [$pair]' \
        /tmp/comparison_pairs.json > /tmp/comparison_pairs_tmp.json
      mv /tmp/comparison_pairs_tmp.json /tmp/comparison_pairs.json
    fi

    # Stocker le déploiement
    DEPLOY_INFO=$(jq -n \
      --arg produit "$APP_ID" \
      --arg version "$CURRENT_VERSION" \
      --arg env "$ENV" \
      --arg namespace "${PROJECT_ID}-${ENV}" \
      --arg tagCommitSha "${TAG_COMMIT_SHA:-}" \
      --arg baseVersion "${PREVIOUS_VERSION:-}" \
      --arg repo "$OWNER_REPO" \
      --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{
        produit: $produit,
        version: $version,
        environnement: $env,
        namespace: $namespace,
        tagCommitSha: $tagCommitSha,
        baseVersion: $baseVersion,
        repo: $repo,
        timestamp: $timestamp
      }')

    jq --argjson d "$DEPLOY_INFO" '. + [$d]' \
      /tmp/all_deployments_info.json > /tmp/all_deployments_info_tmp.json
    mv /tmp/all_deployments_info_tmp.json /tmp/all_deployments_info.json
    TOTAL_DEPLOYMENTS=$((TOTAL_DEPLOYMENTS + 1))
  done
done

echo "  Total déploiements: $TOTAL_DEPLOYMENTS"
echo "::endgroup::"

# ── Phase 3 : Backend — Cache lookup ──

echo "::group::Phase 3 — Backend: Lookup cache"

PAIRS_COUNT=$(jq 'length' /tmp/comparison_pairs.json)
CACHED_COMPARISONS=0
echo "{}" > /tmp/cached_comparisons.json
echo "[]" > /tmp/uncached_pairs.json

if [ "$PAIRS_COUNT" -gt 0 ]; then
  LOOKUP_PAYLOAD=$(jq -n --slurpfile pairs /tmp/comparison_pairs.json '{pairs: $pairs[0]}')

  echo "  → $PAIRS_COUNT paires à vérifier"

  LOOKUP_RESPONSE=$(curl -sf \
    -X POST \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer ${DEPLOY_API_TOKEN:-}" \
    -d "$LOOKUP_PAYLOAD" \
    "${BACKEND_URL}/api/v1/deployments/comparisons/lookup" 2>/dev/null || echo "{}")

  if [ -n "$LOOKUP_RESPONSE" ] && [ "$LOOKUP_RESPONSE" != "{}" ]; then
    echo "$LOOKUP_RESPONSE" | jq '.cached // {}' > /tmp/cached_comparisons.json
    CACHED_COMPARISONS=$(echo "$LOOKUP_RESPONSE" | jq '.totalCached // 0')
    echo "  ✓ $CACHED_COMPARISONS en cache"

    echo "$LOOKUP_RESPONSE" | jq '.uncached // []' > /tmp/uncached_pairs.json
  else
    echo "  ⚠ Cache lookup échoué, tout sera comparé"
    cp /tmp/comparison_pairs.json /tmp/uncached_pairs.json
  fi
else
  echo "  → Aucune paire"
fi

echo "::endgroup::"

# ── Phase 4 : GraphQL — Commits entre tags (non cachés) ──

fetch_commits_graphql /tmp/uncached_pairs.json

# ── Phase 5 : Assemblage ──

echo "::group::Phase 5 — Assemblage du payload"

NEW_COMPARISONS=$(jq 'keys | length' /tmp/graphql_comparisons.json)
TOTAL_COMPARISONS=$((CACHED_COMPARISONS + NEW_COMPARISONS))

# Fusionner cache + nouvelles comparaisons
jq -s '.[0] * .[1]' \
  /tmp/cached_comparisons.json \
  /tmp/graphql_comparisons.json > /tmp/all_comparisons.json

# Construire le payload final
jq -n \
  --slurpfile deploys /tmp/all_deployments_info.json \
  --slurpfile comparisons /tmp/all_comparisons.json \
  --arg runId "${GITHUB_RUN_ID:-unknown}" \
  --arg triggeredBy "${GITHUB_TRIGGERING_ACTOR:-schedule}" \
  --argjson cachedComps "$CACHED_COMPARISONS" \
  --argjson newComps "$NEW_COMPARISONS" '

  $comparisons[0] as $comp_map |

  [
    $deploys[0][] | . as $d |
    (
      if $d.baseVersion != "" then
        ($d.produit + "|" + $d.baseVersion + "|" + $d.version) as $key |
        $comp_map[$key] // null
      else
        null
      end
    ) as $comparison |
    {
      produit: $d.produit,
      version: $d.version,
      environnement: $d.environnement,
      timestamp: $d.timestamp,
      namespace: $d.namespace,
      tagCommitSha: $d.tagCommitSha,
      comparaison: (
        if $comparison != null then
          $comparison + {
            baseVersion: $d.baseVersion,
            headVersion: $d.version
          }
        else null end
      )
    }
  ] as $all_deploys |

  ($all_deploys | group_by(.environnement)) as $groups |

  {
    results: [
      $groups[] |
      {
        organisation: "rdapp",
        environnement: .[0].environnement,
        deployments: .
      }
    ],
    runId: $runId,
    triggeredBy: $triggeredBy,
    metadata: {
      totalDeployments: ($all_deploys | length),
      totalComparisons: ($cachedComps + $newComps),
      cachedComparisons: $cachedComps,
      newComparisons: $newComps
    }
  }
' > /tmp/deployments-payload.json

echo "::endgroup::"

# ── Résumé ──

PAYLOAD_SIZE=$(wc -c < /tmp/deployments-payload.json | tr -d ' ')
PAYLOAD_SIZE_KB=$((PAYLOAD_SIZE / 1024))
GRAPHQL_REPOS=$(jq 'keys | length' /tmp/tags_by_repo.json)
UNCACHED_COUNT=$(jq 'length' /tmp/uncached_pairs.json)

echo ""
echo "═══════════════════════════════════════════════════════════"
echo "  Payload: ${PAYLOAD_SIZE_KB} KB"
echo "  Déploiements: ${TOTAL_DEPLOYMENTS}"
echo "  Comparaisons: ${TOTAL_COMPARISONS} (cache: ${CACHED_COMPARISONS}, nouvelles: ${NEW_COMPARISONS})"
echo "  ─────────────────────────────────────────────────────"
echo "  Appels GraphQL tags:    $(( (GRAPHQL_REPOS + 49) / 50 )) batch(es) ($GRAPHQL_REPOS repos)"
echo "  Appels GraphQL commits: $(( (UNCACHED_COUNT + GRAPHQL_BATCH_SIZE - 1) / GRAPHQL_BATCH_SIZE )) batch(es) ($UNCACHED_COUNT paires)"
echo "  Appels REST GitHub:     0"
echo "═══════════════════════════════════════════════════════════"

# ── Nettoyage ──

rm -f /tmp/tags_by_repo.json /tmp/all_deployments_info.json \
      /tmp/comparison_pairs.json /tmp/uncached_pairs.json \
      /tmp/cached_comparisons.json /tmp/graphql_comparisons.json \
      /tmp/all_comparisons.json
