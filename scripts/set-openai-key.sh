#!/usr/bin/env bash
# Update the OpenAI API key used by the local agentgateway container.
# Usage: ./scripts/set-openai-key.sh sk-your-real-key
set -euo pipefail
KEY="${1:-}"
if [[ -z "$KEY" ]]; then
  echo "Usage: $0 <openai-api-key>" >&2
  exit 1
fi
mkdir -p .secrets
printf '%s\n' "$KEY" > .secrets/openai-api-key
chmod 600 .secrets/openai-api-key
export OPENAI_API_KEY="$KEY"
docker rm -f agentgateway >/dev/null
docker run -d --name agentgateway --restart unless-stopped \
  -v "$(pwd)/standalone/config.yaml:/config.yaml:ro" \
  -p 8080:4000 \
  -p 127.0.0.1:15000:15000 \
  -e ADMIN_ADDR=0.0.0.0:15000 \
  -e OPENAI_API_KEY \
  cr.agentgateway.dev/agentgateway:v1.2.1 \
  -f /config.yaml
echo "Updated. Test: curl -sS localhost:8080/v1/chat/completions -H content-type:application/json -d '{\"model\":\"gpt-4o-mini\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}'"
