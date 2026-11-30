# matias-infra

Infraestrutura de produção do Matias (VPS): compose, nginx e (em breve) o
`deploy.sh` do blue-green e os testes dele.

## Layout

| Arquivo | Função |
|---|---|
| `compose.infra.yaml` | Permanente: postgres, pgAdmin e nginx |
| `compose.app.yml` | Uma cor (blue/green) de backend + front, imagens do GHCR |
| `nginx/conf.d/matias.conf` | Servers público (80/443) e interno (8081) |
| `nginx/conf.d/active.conf` | **Estado** (qual cor está ativa). Não vai pro Git; veja `active.conf.example` |
| `nginx/snippets/app.conf` | Rotas públicas (webhooks → backend, resto → front) |
| `env/*.env` | Segredos. Não vão pro Git; veja os `*.example` |
| `.env` | `GHCR_OWNER` (veja `.env.example`) |

## Primeira instalação na VPS

```bash
cp .env.example .env                 # ajuste GHCR_OWNER
cp nginx/conf.d/active.conf.example nginx/conf.d/active.conf
for f in env/*.example; do cp "$f" "${f%.example}"; done   # e preencha os env
chmod 600 env/*.env
docker network create matias_net
```

## Tags

Cada serviço tem a sua tag, que é o hash curto do commit que gerou a imagem:

- `BACK_TAG`  → `ghcr.io/<owner>/matias-backend:<tag>` (e `matias-migrate:<tag>`)
- `FRONT_TAG` → `ghcr.io/<owner>/matias-front:<tag>`

Sempre suba um serviço por nome (`... up -d backend` ou `... up -d frontend`).
