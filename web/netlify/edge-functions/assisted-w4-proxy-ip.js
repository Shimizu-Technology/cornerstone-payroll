const STAFF_SITE_ID = '1b8a6258-1c42-4257-aed5-84616b44b504'
const ASSERTION_HEADER = 'X-Assisted-W4-Proxy-Assertion'
const encode = new TextEncoder()

export const config = {
  method: 'POST',
  path: [
    '/api/v1/admin/employees/:employee_id/w4_assisted_sessions',
    '/api/v1/client/employees/:employee_id/w4_assisted_sessions',
    '/api/v1/assisted_w4/sessions/redeem',
    '/api/v1/assisted_w4/sessions/abort',
    '/api/v1/assisted_w4/sessions/cancel',
  ],
}

function base64url(bytes) {
  return btoa(String.fromCharCode(...bytes)).replaceAll('+', '-').replaceAll('/', '_').replace(/=+$/, '')
}

async function sign(claims, secret) {
  const input = `${base64url(encode.encode('{"alg":"HS256"}'))}.${base64url(encode.encode(JSON.stringify(claims)))}`
  const key = await crypto.subtle.importKey('raw', encode.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'])
  const signature = await crypto.subtle.sign('HMAC', key, encode.encode(input))
  return `${input}.${base64url(new Uint8Array(signature))}`
}

export default async function assistedW4ProxyIp(request, context) {
  if (context.site.id !== STAFF_SITE_ID || context.deploy.context !== 'production') return

  const secret = Netlify.env.get('ASSISTED_W4_PROXY_SIGNING_SECRET')
  if (!secret?.trim() || !context.ip) return

  const assertion = await sign({
    iss: 'netlify',
    netlify_id: context.site.id,
    deploy_context: context.deploy.context,
    exp: Math.floor(Date.now() / 1000) + 30,
    ip: context.ip,
  }, secret)

  // Netlify continues into the existing _redirects proxy with its cookie handling.
  const headers = new Headers(request.headers)
  headers.set(ASSERTION_HEADER, assertion)
  return context.next(new Request(request, { headers }), { sendConditionalRequest: true })
}
