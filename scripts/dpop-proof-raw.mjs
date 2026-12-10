import { createHash, randomUUID, webcrypto } from 'node:crypto';
import { readFile, writeFile } from 'node:fs/promises';

// Helper de teste do smoke DPoP (issue #73).
//
// O backend gera a prova com `new URL(url).toString()`. A WHATWG URL remove a
// porta default: `https://host:443/x` vira `https://host/x`. Para exercitar a
// normalização de `htu` com `:443` explícito, esta variante preserva o valor
// literal (sem query/fragment). Não use em produção fora do smoke.

const { subtle } = webcrypto;
const ALGORITHM = { name: 'ECDSA', namedCurve: 'P-256' };
const KEY_FILE = process.env.DPOP_KEY_FILE ?? '.dpop-key.json';

const [method, literalUrl, tokenInput] = process.argv.slice(2);
if (!method || !literalUrl || (tokenInput !== undefined && tokenInput !== '--token-stdin')) {
  console.error('uso: node scripts/dpop-proof-raw.mjs <METODO> <HTU_LITERAL> [--token-stdin]');
  process.exit(1);
}
// O token só entra por stdin (--token-stdin); nunca por argv/log.
const accessToken = tokenInput === '--token-stdin'
  ? (await new Promise((resolve, reject) => {
      let value = '';
      process.stdin.setEncoding('utf8');
      process.stdin.on('data', (chunk) => { value += chunk; });
      process.stdin.on('end', () => resolve(value.replace(/\r?\n$/, '')));
      process.stdin.on('error', reject);
    }))
  : undefined;

const base64url = (data) => Buffer.from(data).toString('base64url');

async function loadPrivateJwk() {
  try {
    return JSON.parse(await readFile(KEY_FILE, 'utf8'));
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
    const pair = await subtle.generateKey(ALGORITHM, true, ['sign', 'verify']);
    const jwk = await subtle.exportKey('jwk', pair.privateKey);
    await writeFile(KEY_FILE, JSON.stringify(jwk), { mode: 0o600 });
    return jwk;
  }
}

const hashIndex = literalUrl.indexOf('#');
const withoutHash = hashIndex === -1 ? literalUrl : literalUrl.slice(0, hashIndex);
const queryIndex = withoutHash.indexOf('?');
const htu = queryIndex === -1 ? withoutHash : withoutHash.slice(0, queryIndex);

// Valida que o valor é uma URL absoluta, mas mantém a representação literal.
new URL(htu);

const privateJwk = await loadPrivateJwk();
const privateKey = await subtle.importKey('jwk', privateJwk, ALGORITHM, false, ['sign']);
const { kty, crv, x, y } = privateJwk;

const header = { typ: 'dpop+jwt', alg: 'ES256', jwk: { kty, crv, x, y } };
const payload = {
  htm: method.toUpperCase(),
  htu,
  iat: Math.floor(Date.now() / 1000),
  jti: randomUUID(),
  ...(accessToken && { ath: base64url(createHash('sha256').update(accessToken).digest()) }),
};

const signingInput = `${base64url(JSON.stringify(header))}.${base64url(JSON.stringify(payload))}`;
const signature = await subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, privateKey, Buffer.from(signingInput));
process.stdout.write(`${signingInput}.${base64url(signature)}\n`);
