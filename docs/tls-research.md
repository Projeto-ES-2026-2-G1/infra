# Pesquisa I11 — HTTPS/TLS no ambiente exposto

> Fontes: docs oficiais Traefik/cert-manager/K3s/Let's Encrypt (nov/2026). Objetivo: TLS no ingress com smoke-test HTTPS de fora da rede, no cluster K3s v1.37.2+k3s1 (VM única) com Traefik embutido.

## TL;DR dos fatos que mudam a decisão

- **Let's Encrypt (limites atuais)**: 50 certs/domínio registrado/7 dias; 5 certs/7 dias por conjunto exato de identificadores; 5 falhas de autorização/hora/identificador; renovações via ARI são isentas. Perfis ACME: `classic` (90d, default), `shortlived` (~160h), `tlsserver`. Certificados para **IP público** existem, mas só no perfil `shortlived`.
- **K3s v1.37 embarca Traefik chart v41**: chaves `persistence.*` e `certificatesResolvers.*` disponíveis via `HelmChartConfig` em `kube-system`.
- **cert-manager atual v1.21.3**: desde v1.18 há `spec.acme.profile` e `waitInsteadOfSelfCheck` (feita para NAT/hairpin loopback).
- **nip.io/sslip.io NÃO estão na Public Suffix List** → cota do LE é global e compartilhada (relatos de 429). **duckdns.org está na PSL** → cota própria por subdomínio.

## 1) cert-manager no K3s (HTTP-01 / DNS-01)

**Veredito**: padrão de mercado, renovação automática + troca de emissor em 1 linha; custo ~6 CRDs + 3 deployments.

```bash
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version v1.21.3 --namespace cert-manager --create-namespace \
  --set crds.enabled=true
kubectl -n cert-manager rollout status deploy/cert-manager-webhook
```

ClusterIssuer HTTP-01 (com Traefik):

```yaml
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: letsencrypt-staging}
spec:
  acme:
    server: https://acme-staging-v02.api.letsencrypt.org/directory
    email: equipe@universidade.br
    privateKeySecretRef: {name: le-staging-account}
    solvers:
      - http01:
          ingress:
            ingressClassName: traefik   # obrigatório para o solver ser roteado
        # waitInsteadOfSelfCheck: 30s   # se a VM estiver atrás de NAT/hairpin
```

Ingress (ingress-shim cria o `Certificate` sozinho):

```yaml
metadata:
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt-staging
spec:
  ingressClassName: traefik
  tls: [{hosts: [simplimei.duckdns.org], secretName: simplimei-tls}]
```

- **DNS-01**: providers nativos (Cloudflare, Route53, azureDNS...). Para DuckDNS **não há provider nativo** — exigiria webhook de terceiros (`cert-manager-webhook-duckdns`). Para ClusterIssuer, o Secret DNS fica no namespace `cert-manager`.
- **Prós**: renovação automática, diagnóstico legível (`kubectl get certificate/order/challenge`), Secret `kubernetes.io/tls`, portável para qualquer ingress/Gateway API.
- **Contras**: pesado para 1 host; webhook fora = falha silenciosa; `helm uninstall` não remove CRDs.

## 2) Traefik embutido com ACME (`certificatesResolvers`)

**Verdicto**: **mais simples-robusto quando existe domínio** — ~25 linhas de HelmChartConfig, zero CRDs.

```yaml
# /var/lib/rancher/k3s/server/manifests/traefik-config.yaml
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata: {name: traefik, namespace: kube-system}
spec:
  valuesContent: |-
    persistence:            # SEM isso acme.json vive em emptyDir e morre a cada restart
      enabled: true
      size: 128Mi
    certificatesResolvers:
      le:
        acme:
          email: equipe@universidade.br
          storage: /data/acme.json
          caServer: https://acme-staging-v02.api.letsencrypt.org/directory
          httpChallenge:
            entryPoint: web
```

DNS-01 com DuckDNS (só saída de rede, sem porta 80):

```yaml
    envFrom:
      - secretRef: {name: duckdns}
    certificatesResolvers:
      le:
        acme:
          dnsChallenge:
            provider: duckdns          # lego; token em DUCKDNS_TOKEN
            resolvers: ["1.1.1.1:53"]
```

Ingress: annotations `traefik.ingress.kubernetes.io/router.tls: "true"` + `router.tls.certresolver: le`, com `tls: [{hosts, secretName}]`.

- **Prós**: sem CRDs, renovação sozinha (30d antes do expiry), DNS-01 via lego (~100 providers).
- **Contras**: estado ACME é arquivo local (não escala >1 réplica — irrelevante em 1 VM); observabilidade só via logs do Traefik; não portável.

## 3) Sem domínio público

| Opção | HTTP-01? | Risco | Veredito |
|---|---|---|---|
| `IP.nip.io`/`sslip.io` | Sim | Cota LE global compartilhada (429 aleatório); DNS de terceiro no caminho crítico | Só demo; **evitar** na entrega |
| **DuckDNS** (`simplimei.duckdns.org`) | Sim (se porta 80 exposta) | Token = credencial de zona; domínio de terceiro | **Melhor opção gratuita** |
| Domínio próprio (~R$40/ano) | Sim | Registro + A/AAAA + inbound 80/443 | Melhor se o time topar |
| Cert de IP (LE `shortlived`) | Sim | 160h de validade; suporte irregular | Não recomendado |

- VM atrás de NAT sem port-forward: HTTP-01/TLS-ALPN-01 impossíveis → só **DNS-01** (precisa apenas de saída HTTPS + API do DNS).
- Hairpin NAT (acessar IP público de dentro da LAN) quebra o self-check → `waitInsteadOfSelfCheck: 30s` (cert-manager) ou `dnsChallenge.propagation.delayBeforeChecks` (Traefik).

## 4) Let's Encrypt staging → produção

- **Sempre staging primeiro** (`acme-staging-v02`): depura DNS/porta 80/ingressClass sem rate limit. Cert vem de CA não confiável ("Fake LE Intermediate X1") — não é bug.
- **Produção** só depois de: DNS resolvendo de fora (`dig`), 80/443 alcançáveis, `Certificate Ready=True` no staging, redirect funcionando.
- Troca: cert-manager → novo ClusterIssuer mudando `server` + annotation; Traefik → `caServer` no HelmChartConfig (não precisa apagar `acme.json`).
- LE vai migrar default 90 → **45 dias** (anúncio 2025): monitorar validade, não assumir 90d.

## 5) Smoke-test HTTPS de fora da rede

> Procedimento operacional oficial: runbook §TLS/HTTPS (`docs/runbook.md`) — esta seção é a justificativa do método (4 camadas, rede externa, sem `-k`).

Validar em 4 camadas, rodando de **outra rede** (hotspot 4G — nunca de dentro da VM/LAN):

```bash
H=simplimei.duckdns.org
dig +short A $H; dig +short AAAA $H              # 1) DNS de fora
nc -vz $H 80; nc -vz $H 443                      # 2) portas
openssl s_client -connect $H:443 -servername $H </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates  # 3) cadeia/emissor/validade
openssl s_client -connect $H:443 -servername $H \
  -CAfile /etc/ssl/certs/ca-certificates.crt </dev/null 2>&1 \
  | grep "Verify return code"                    # 3b) cadeia vs trust store
openssl s_client -connect $H:443 -servername $H </dev/null 2>/dev/null \
  | openssl x509 -noout -checkend 604800         # 3c) validade > 7 dias
curl -sS -o /dev/null -w '%{http_code} tls_verify=%{ssl_verify_result}\n' \
  https://$H/api/health                          # 4) HTTPS real (verify=0 = passe)
curl -sSI http://$H | head -3                    # 4b) ATENÇÃO: sem redirect por padrão (router também atende em web) — 200 em claro é esperado
```

- `%{ssl_verify_result}=0` é o passe; `20`/`60` = cadeia/CA — **não** resolver com `-k`.
- `curl -k` nunca como evidência de aceite; ISRG Root X1 já vem no `ca-certificates` do Ubuntu.
- Registrar na issue: `issuer=`, `notAfter=` e o output do `curl -w` literais.
- "De fora da rede" neste ambiente = outra máquina da LAN que roteia até a VM (não a VM, não de dentro do cluster); hotspot/4G só se aplicarem quando houver exposição pública — hoje não há. Registrar essa redefinição como decisão na issue.

## 6) Alternativa sem ACME: self-signed / CA interna

- **CA interna** (cert-manager `SelfSigned` → root `isCA` → `ClusterIssuer CA`): leaf renovado automaticamente, `curl --cacert root.crt` verifica de verdade, sem warning no browser com a root distribuída. Custo: 3 YAML.
- **Self-signed folha** (1 comando `openssl req -x509` + `create secret tls`): SAN obrigatório; aceita `-k` só rotulado como "LAN-only".
- **Prós**: funciona hoje, sem domínio/porta 80/rate limit, demo determinística.
- **Contras**: exige distribuir a root nos clientes (TOFU/`-k` não é verificação); "de fora da rede" fica parcialmente cumprido.

## Recomendação final

**Principal (sem domínio garantido)**: cert-manager + CA interna — TLS real no ingress, renovação automática, funciona sem domínio/porta 80/rede do time. O upgrade para Let's Encrypt depois é trocar a annotation **+ criar um `ClusterIssuer` ACME** (email, solver, staging→prod) e as pré-condições de rede/DNS do §3. Critérios de aceite: `kubectl get certificate` → `Ready=True`; `openssl s_client -CAfile root-ca.crt` → `Verify return code: 0 (ok)`; `notAfter` no futuro; `curl` sem `-k` com a root distribuída (sem redirect HTTP→HTTPS por padrão: o router também atende em `web`; redirect exige middleware — escopo futuro).

**Alternativo (quando houver exposição pública)**:
1. IP público + 80/443 inbound → **Traefik ACME HTTP-01** com domínio próprio (25 linhas, sem CRDs).
2. Só saída (NAT sem port-forward) → **Traefik ACME DNS-01 + DuckDNS**.
3. cert-manager + LE se quiser portabilidade/Gateway API ou provider DNS corporativo.
4. **Evitar** nip.io/sslip.io como base de aceite (429 global intermitente).

**Descarte consciente**: Nginx/HAProxy com TLS na frente da VM — segundo proxy para manter, ganho zero sobre o Traefik já presente.

## Referências

- https://docs.k3s.io/networking/networking-services · https://docs.k3s.io/add-ons/helm
- https://doc.traefik.io/traefik/reference/install-configuration/tls/certificate-resolvers/acme/
- https://cert-manager.io/docs/installation/helm/ · https://cert-manager.io/docs/usage/ingress/ · https://cert-manager.io/docs/configuration/acme/ · https://cert-manager.io/docs/configuration/selfsigned/ · https://cert-manager.io/docs/configuration/ca/
- https://letsencrypt.org/docs/rate-limits/ · https://letsencrypt.org/docs/staging-environment/ · https://letsencrypt.org/docs/profiles/ · https://letsencrypt.org/docs/challenge-types/
- https://go-acme.github.io/lego/dns/duckdns/ · https://nip.io/ · https://publicsuffix.org/list/public_suffix_list.dat
