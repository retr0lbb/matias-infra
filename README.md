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

## deploy.sh

```bash
./deploy.sh deploy   backend <tag>   # migrate + sobe a cor inativa + troca + verifica
./deploy.sh deploy   front   <tag>
./deploy.sh rollback backend|front   # volta para a cor anterior
./deploy.sh status
```

Fluxo de um `deploy`: lock → (backend) migrations → sobe a cor inativa e espera o
healthcheck → smoke test direto → troca o `active.conf` + `nginx -t` + reload →
verifica pelo proxy → para a cor antiga (fica disponível para `rollback`).
Se falhar antes da troca, nada muda. Se falhar depois, volta sozinho.

| Saída | Significado |
|---|---|
| 0 | sucesso |
| 1 | falhou antes da troca (nada mudou) |
| 2 | falhou depois da troca e voltou sozinho |
| 3 | uso incorreto / configuração inválida |
| 4 | outro deploy em andamento |
| 5 | falhou e não conseguiu voltar (intervenção manual) |

## Testes

`bash tests/run.sh` roda o `deploy.sh` de verdade contra um stack descartável
(containers `mtest-*`, rede `mtest_net`, porta `18080`) com apps de mentira.
Não encosta na produção. O workflow `test-deploy` roda isso a cada PR que mexa
no script, nos testes ou nos composes.


<<<<<<< HEAD
nimrod
=======
1. deploy on 2026-11-30 11:40
>>>>>>> 8605bd371dacaabcefe842ddacfb0e857ad8184a
