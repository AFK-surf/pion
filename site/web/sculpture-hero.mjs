// Pion Official Website — Pure Velvet Matte Obsidian Mobius Ring
// + 2.5D Depth-Integrated Basalt Valley Fusion (ringDepth = 0.26, coverUV-locked grounding)
// + Schwarzschild/Kerr Gravitational Lensing & Expanding Deep Void Transition
//   - Pure 100% Homogeneous Deep Velvet Matte Obsidian (Oren-Nayar 0.84, ZERO clearcoat, ZERO glossy specular)
//   - Split-pass + tight AABB scissor + zero-ghosting TAAU + terrain-adaptive RCAS

const VS_FULL = `#version 300 es
out vec2 v_uv;
void main() {
  vec2 p = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);
  v_uv = p * 0.5 + 0.5;
  gl_Position = vec4(p, 0.0, 1.0);
}`;

const VS_RECT = `#version 300 es
uniform vec4 u_rect;
out vec2 v_uv;
void main() {
  vec2 c = vec2((gl_VertexID == 1 || gl_VertexID == 3) ? 1.0 : 0.0, (gl_VertexID >= 2) ? 1.0 : 0.0);
  v_uv = mix(u_rect.xy, u_rect.zw, c);
  gl_Position = vec4(v_uv * 2.0 - 1.0, 0.0, 1.0);
}`;

// ============================================================================
// PASS 0: EXACT LOCKED v18.0 ARCHITECTURAL STUDIO ENVIRONMENT DOME (128x64)
// ============================================================================
const FS_ENV = `#version 300 es
precision highp float;
in vec2 v_uv;
out vec4 fragColor;
uniform float u_dayMix;
uniform vec2 u_light;
uniform float u_envHdr;
uniform float u_slitMix;
const float PI = 3.14159265359;

float rectBlade(vec3 d, vec3 centerDir, vec3 axisU, float halfU, float halfV) {
  vec3 c = normalize(centerDir);
  vec3 u = normalize(axisU - c * dot(axisU, c));
  vec3 v = cross(c, u);
  float proj = dot(d, c);
  if (proj <= 0.0) return 0.0;
  vec2 uv = vec2(dot(d, u), dot(d, v)) / max(proj, 0.14);
  float blur = 0.055;
  float loU = max(halfU - blur * 0.35, 0.0);
  float hiU = max(halfU + blur, loU + 0.002);
  float loV = max(halfV - blur * 0.35, 0.0);
  float hiV = max(halfV + blur, loV + 0.002);
  float sx = 1.0 - smoothstep(loU, hiU, abs(uv.x));
  float sy = 1.0 - smoothstep(loV, hiV, abs(uv.y));
  return sx * sy * smoothstep(0.0, 0.22, proj);
}

void main() {
  float lon = (v_uv.x - 0.5) * 2.0 * PI;
  float lat = (v_uv.y - 0.5) * PI;
  float cl = cos(lat);
  vec3 d = vec3(cl * cos(lon), sin(lat), cl * sin(lon));

  // Daylight museum gallery dome (exact v18.0 mode == 2)
  float sky = smoothstep(-0.22, 0.85, d.y);
  vec3 colLight = mix(vec3(0.56, 0.57, 0.59), vec3(1.42, 1.43, 1.46), sky);
  float negFlagL = rectBlade(d, vec3(-3.4, 0.55, 2.1), vec3(0.0, 1.0, 0.0), 0.68, 0.30);
  float negFlagR = rectBlade(d, vec3( 3.8, 0.35, 1.5), vec3(0.0, 1.0, 0.0), 0.64, 0.26);
  float negTop   = rectBlade(d, vec3( 0.2, 2.2, -3.6), vec3(1.0, 0.0, 0.0), 0.55, 0.22);
  float skylight = rectBlade(d, vec3(u_light.x * 2.5 - 0.5, 4.9, 1.4), vec3(1.0, 0.0, 0.0), 0.48, 0.20);
  float sideWin  = rectBlade(d, vec3(-5.0, 2.5, -1.1), vec3(0.0, 1.0, 0.0), 0.52, 0.14);
  colLight *= (1.0 - 0.90 * negFlagL) * (1.0 - 0.86 * negFlagR) * (1.0 - 0.65 * negTop);
  colLight += vec3(3.8, 3.85, 3.92) * skylight;
  colLight += vec3(3.1, 3.16, 3.24) * sideWin;
  colLight = max(colLight, vec3(0.015));

  // Dark architectural studio dome (exact v18.0 mode == 0 slit / mode == 1 studio)
  float snoot  = rectBlade(d, vec3(-1.05, 4.45,  2.55), vec3(1.0, 0.0, 0.0), 0.22, 0.15);
  float rimL   = rectBlade(d, vec3(-5.8,  2.15, -1.75), vec3(0.0, 1.0, 0.0), 0.56, 0.095);
  float rimR   = rectBlade(d, vec3( 5.6,  1.90, -2.10), vec3(0.0, 1.0, 0.0), 0.50, 0.105);
  float keyL   = rectBlade(d, vec3(-2.6,  3.25,  2.20), vec3(0.0, 1.0, 0.0), 0.30, 0.12);
  float keyR   = rectBlade(d, vec3( 2.8,  2.35,  2.40), vec3(0.0, 1.0, 0.0), 0.24, 0.09);
  float backHi = rectBlade(d, vec3( 0.3,  3.60, -4.40), vec3(1.0, 0.0, 0.0), 0.36, 0.085);

  vec3 baseDark = vec3(0.00025, 0.00028, 0.00036);
  float flBounce = (1.0 - smoothstep(-0.55, -0.08, d.y)) * exp(-d.x * d.x * 2.4);
  baseDark += vec3(0.015, 0.016, 0.018) * flBounce;

  vec3 slA = normalize(vec3(u_light.x * 3.8 - 2.9, 3.9 - u_light.y * 1.4, 2.5));
  vec3 slB = normalize(vec3(u_light.x * 3.8 + 0.05, 4.3 - u_light.y * 1.2, 2.7));
  vec3 slC = normalize(vec3(u_light.x * 3.8 + 3.0, 3.0 - u_light.y * 1.5, 2.3));
  vec3 colSlit = baseDark;
  colSlit += vec3(7.60, 7.68, 7.82) * rectBlade(d, slA, vec3(0.45, 0.89, 0.0), 0.72, 0.036);
  colSlit += vec3(8.50, 8.58, 8.70) * rectBlade(d, slB, vec3(0.45, 0.89, 0.0), 0.78, 0.032);
  colSlit += vec3(5.60, 5.58, 5.52) * rectBlade(d, slC, vec3(0.45, 0.89, 0.0), 0.68, 0.036);
  colSlit += vec3(6.20, 6.30, 6.45) * rimL;
  colSlit += vec3(3.70, 3.68, 3.62) * rimR;
  colSlit += vec3(3.10, 3.14, 3.22) * backHi;

  vec3 curDir = normalize(vec3(u_light.x * 4.5 - 0.9, 3.2 - u_light.y * 2.0, 2.65));
  float curBlade = rectBlade(d, curDir, vec3(0.0, 1.0, 0.0), 0.22, 0.095);
  vec3 colStudio = baseDark;
  colStudio += vec3(4.80, 4.88, 5.00) * snoot;
  colStudio += vec3(5.60, 5.76, 6.02) * rimL;
  colStudio += vec3(3.45, 3.38, 3.26) * rimR;
  colStudio += vec3(4.20, 4.26, 4.38) * keyL;
  colStudio += vec3(2.85, 2.90, 2.98) * keyR;
  colStudio += vec3(3.05, 3.12, 3.24) * backHi;
  colStudio += vec3(2.60, 2.66, 2.74) * curBlade;

  vec3 colDark = mix(colStudio, colSlit, u_slitMix);
  vec3 col = mix(colDark, colLight, u_dayMix);
  if (u_envHdr < 0.5) col = col / (vec3(1.0) + col);
  fragColor = vec4(col, 1.0);
}`;

const SHARED_MATH = `
const float PI = 3.14159265359;
float pow4(float x) { float c = clamp(x, 0.0, 1.0); float c2 = c * c; return c2 * c2; }
float smax(float a, float b, float k) {
  float h = max(k - abs(a - b), 0.0) / k;
  return max(a, b) + h * h * k * 0.25;
}
vec2 intersectSphere(vec3 ro, vec3 rd, float r) {
  float b = dot(ro, rd);
  float c = dot(ro, ro) - r * r;
  float h = b * b - c;
  if (h < 0.0) return vec2(-1.0);
  h = sqrt(h);
  return vec2(-b - h, -b + h);
}
float hash21(vec2 p) {
  p = fract(p * vec2(234.34, 435.345));
  p += dot(p, p + 34.23);
  return fract(p.x * p.y);
}
vec3 slitLightDir(vec2 curL) {
  return normalize(vec3(-0.56 + curL.x * 0.42, 1.0, 0.34 - curL.y * 0.25));
}
float slitGoboMask(vec3 worldPos, vec2 curL, float slitMix) {
  vec3 ld = slitLightDir(curL);
  vec3 uAx = normalize(cross(ld, vec3(0.0, 0.0, 1.0)));
  float coord = dot(worldPos, uAx) - curL.x * 0.48;
  float s1 = exp(-((coord + 0.56) * (coord + 0.56)) * 34.0);
  float s2 = exp(-((coord - 0.02) * (coord - 0.02)) * 38.0);
  float s3 = exp(-((coord - 0.60) * (coord - 0.60)) * 34.0);
  float raw = clamp(0.14 + 1.38 * (s1 + s2 + s3), 0.14, 1.55);
  return mix(1.0, raw, slitMix);
}
// Exact locked v18.0 AgX tone mapping
vec3 agxTone(vec3 val, float dayMix) {
  float expScale = mix(0.94, 0.88, dayMix);
  val = clamp(val * expScale, vec3(0.0), vec3(64.0));
  const mat3 agx_mat = mat3(
    0.84247906, 0.04232824, 0.04237565,
    0.07843360, 0.87846864, 0.07843360,
    0.07922374, 0.07916613, 0.87914297
  );
  const mat3 agx_inv = mat3(
     1.19687901, -0.05289685, -0.05297164,
    -0.09802088,  1.15190313, -0.09804345,
    -0.09902974, -0.09896118,  1.15107367
  );
  val = clamp(log2(max(agx_mat * val, vec3(1e-6))), -12.47393, 4.026069);
  val = (val + 12.47393) / 16.5;
  vec3 x2 = val * val, x4 = x2 * x2;
  val = 15.5 * x4 * x2 - 40.14 * x4 * val + 31.96 * x4 - 6.868 * x2 * val + 0.4298 * x2 + 0.1191 * val - 0.00232;
  val = clamp((agx_inv * val - 0.005) / 0.995, 0.0, 1.0);
  vec3 luma = vec3(dot(val, vec3(0.2126, 0.7152, 0.0722)));
  val = mix(luma, val, 1.04);
  float gam = mix(1.22, 1.04, dayMix);
  return clamp(pow(max(val, vec3(1e-5)), vec3(gam)), 0.0, 1.0);
}
`;

// ============================================================================
// PASS 1: GRAVITATIONAL LENSING OVER BASALT HORIZON + SINGULARITY VOID EXPANSION
// - Directly samples bg-hero-basalt-light.webp with deflected ray dirOut
// - Restrained Einstein-ring micro-dot lattice localized to gravitational field
// - Smooth black hole singularity expansion swallows basalt horizon into #050507
// ============================================================================
const FS_BG = `#version 300 es
precision highp float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_heroBgTex;
uniform sampler2D u_bgDepthTex;
uniform float u_heroBgReady;
uniform float u_heroBgAspect;
uniform vec2 u_res;
uniform vec2 u_offset;
uniform float u_zoom;
uniform vec2 u_j0;
uniform float u_dayMix;
uniform vec2 u_light;
uniform float u_slitMix;
uniform float u_dotScale;
// The lattice drift, already wrapped to one cell in JS (double precision): see dotDrift().
uniform vec2 u_dotDrift;
uniform float u_time;
uniform float u_voidOpen;
uniform float u_groundY;
uniform float u_isNarrow;
${SHARED_MATH}

float deflectAngle(float b) {
  const float Rs = 0.044, bc = 0.11364;
  float w = 1.0 - smoothstep(0.32, 0.64, b);
  float x = max((b - bc) / Rs, 0.015);
  float invB = Rs / max(b, bc);
  return max(0.0, w * (1.0453 * log(1.0 + 0.60 / x) + 0.80743 * invB + 4.34418 * invB * invB));
}

// Cover-fit image UV from normalized viewport UV (0..1, bottom-up -> top-down texture)
vec2 coverUV(vec2 scrUV, float viewAspect, float imgAspect) {
  vec2 uv = scrUV;
  if (viewAspect > imgAspect) {
    float sc = imgAspect / viewAspect;
    uv.y = uv.y * sc;
  } else {
    float sc = viewAspect / imgAspect;
    uv.x = (uv.x - 0.5) * sc + 0.5;
    // On portrait mobile, push basalt ridges slightly lower so upper mist stays clean behind copy
    uv.y = clamp(uv.y * 0.92 + 0.08, 0.0, 1.0);
  }
  return vec2(clamp(uv.x, 0.002, 0.998), clamp(1.0 - uv.y, 0.002, 0.998));
}

void main() {
  float minDim = min(u_res.x, u_res.y);
  vec2 base = (gl_FragCoord.xy - 0.5 * u_res) / minDim;
  vec2 anchorScreen = u_offset + u_light * vec2(-0.042, 0.030);
  vec2 shift = anchorScreen * vec2(u_res.x / minDim, 1.0) * 0.5;
  vec2 p = (base - shift) / u_zoom + (u_j0 / minDim) / u_zoom;

  vec3 ro = vec3(0.0, 0.22, 8.45);
  vec3 ww = normalize(vec3(0.0, -0.07, 0.0) - ro);
  vec3 uu = normalize(cross(ww, vec3(0.0, 1.0, 0.0)));
  vec3 vv = cross(uu, ww);
  vec3 rd = normalize(p.x * uu + p.y * vv + 2.62 * ww);
  float pxScale = 1.0 / (minDim * u_zoom * 2.62);

  const float rGrav = 0.64;
  const float bCrit = 0.11364;
  float tClosest = -dot(ro, rd);
  vec3 pClosest = ro + rd * tClosest;
  float b = length(pClosest);
  float fwB = max(fwidth(b), pxScale * 8.45 * 1.15);
  float horizonCov = 1.0 - smoothstep(bCrit - fwB * 0.80, bCrit + fwB * 0.80, b);

  float bSafe = max(b, bCrit + 0.0028);
  float theta = atan(pClosest.y, pClosest.x);
  float gravW = 1.0 - smoothstep(bCrit * 1.02, rGrav * 0.98, bSafe);
  float gwMod = 1.0
    + 0.14 * sin(bSafe * 22.0 - u_time * 2.1) * exp(-bSafe * 2.1)
    + 0.08 * cos(2.0 * theta - u_time * 1.15) * gravW;
  float dphi = deflectAngle(bSafe) * gwMod;
  float totalBend = dphi * 1.08;
  vec3 ePerp = pClosest / max(b, 1e-6);
  float cd = cos(dphi), sd = sin(dphi);
  vec3 dirOut = cd * rd - sd * ePerp;
  vec3 perpOut = cd * ePerp + sd * rd;
  float zExit = sqrt(max(rGrav * rGrav - min(bSafe, rGrav) * min(bSafe, rGrav), 0.0));
  vec3 posOut = (b < rGrav) ? (bSafe * perpOut + zExit * dirOut) : ro;

  // Screen-space UV + 2.5D depth-map parallax (foreground cliffs shift slightly more than far mountains)
  vec2 scrUVBase = gl_FragCoord.xy / u_res;
  float viewAspect = u_res.x / max(u_res.y, 1.0);
  vec2 bhCenterUV = (shift * minDim + 0.5 * u_res) / u_res;
  vec2 dCenter = (scrUVBase - bhCenterUV) * vec2(viewAspect, 1.0);
  float rScreen = length(dCenter);
  float maxCorner = length(vec2(max(bhCenterUV.x, 1.0 - bhCenterUV.x) * viewAspect, max(bhCenterUV.y, 1.0 - bhCenterUV.y))) + 0.18;

  // Smooth cubic-like radius expansion driven by u_voidOpen (0 -> 1)
  float vo = clamp(u_voidOpen, 0.0, 1.0);
  float voEase = vo * vo * (3.0 - 2.0 * vo);
  float voidR = mix(0.0, maxCorner, voEase);
  float edgeWidth = mix(0.035, 0.11, sin(vo * PI));
  // smoothstep(0, 0.05, vo) eases the void in from zero so the first scroll step never jumps
  float voidMask = (1.0 - smoothstep(voidR - edgeWidth, voidR + edgeWidth * 0.65, rScreen)) * smoothstep(0.0, 0.05, vo);
  float tRim = (rScreen - voidR) / max(edgeWidth * 0.42, 0.014);
  float rimBand = (vo > 0.002 && vo < 0.996) ? exp(-tRim * tRim) * sin(vo * PI) : 0.0;
  vec2 radialDir = dCenter / max(rScreen, 1e-4);

  float worldVis = u_dayMix * (1.0 - voidMask);

  const float ringDepth = 0.26;
  vec2 baseTexUV = coverUV(scrUVBase, viewAspect, u_heroBgAspect);
  float dSmoothBg = 0.0;
  if (u_heroBgReady > 0.5) {
    vec2 dEps = vec2(1.25 / 1344.0, 1.25 / 756.0);
    float dC0 = texture(u_bgDepthTex, baseTexUV).r;
    float dL0 = texture(u_bgDepthTex, clamp(baseTexUV - vec2(dEps.x, 0.0), vec2(0.002), vec2(0.998))).r;
    float dR0 = texture(u_bgDepthTex, clamp(baseTexUV + vec2(dEps.x, 0.0), vec2(0.002), vec2(0.998))).r;
    float dU0 = texture(u_bgDepthTex, clamp(baseTexUV - vec2(0.0, dEps.y), vec2(0.002), vec2(0.998))).r;
    float dD0 = texture(u_bgDepthTex, clamp(baseTexUV + vec2(0.0, dEps.y), vec2(0.002), vec2(0.998))).r;
    dSmoothBg = (dC0 * 2.0 + dL0 + dR0 + dU0 + dD0) / 6.0;
  }
  vec2 dlBg = u_light - vec2(0.08, -0.05);
  vec2 parOff = vec2(-dlBg.x * 0.006, dlBg.y * 0.004) * dSmoothBg * worldVis;
  vec2 pTexUV = clamp(baseTexUV + parOff, vec2(0.002), vec2(0.998));
  float bgDepth = (u_heroBgReady > 0.5) ? texture(u_bgDepthTex, pTexUV).r : 0.0;

  // Gravity only shows once the scroll heads into deep space: the settled daylight view (u_voidOpen = 0)
  // has no dark core, no halo and no lensed background, so the ring frames clean, unwarped mist.
  float gravIn = smoothstep(0.05, 0.45, clamp(u_voidOpen, 0.0, 1.0));

  // Bounded continuous Schwarzschild lensing ONLY for background behind the ring (bgDepth < ringDepth),
  // fading in with gravIn so daylight ridges are never folded up over the sky behind the core.
  float dphiBg = mix(0.30, 0.035, u_dayMix) * tanh(dphi * 0.85) * gravIn;
  float cdBg = cos(dphiBg), sdBg = sin(dphiBg);
  vec3 dirBg = cdBg * rd - sdBg * ePerp;
  float dzBg = max(dot(dirBg, ww), 0.25);
  vec2 pBg = vec2(dot(dirBg, uu), dot(dirBg, vv)) * (2.62 / dzBg);
  vec2 scrUVLensed = ((pBg * u_zoom + shift) * minDim + 0.5 * u_res) / u_res;
  float skyGuard = smoothstep(u_groundY - 0.02, u_groundY + 0.06, scrUVBase.y);
  float minLensedY = mix(0.42, u_groundY + 0.01, u_dayMix);
  scrUVLensed.y = max(scrUVLensed.y, mix(0.02, minLensedY, skyGuard));
  vec2 refractedUV = scrUVLensed - radialDir * (rimBand * 0.028) / vec2(viewAspect, 1.0);

  // Sample bg-hero-basalt-light.webp with authentic 2.5D depth-aware lensing
  vec3 lightCol;
  if (u_heroBgReady > 0.5) {
    vec3 colBase = texture(u_heroBgTex, pTexUV).rgb;
    vec2 lensTexUV = clamp(coverUV(refractedUV, viewAspect, u_heroBgAspect) + parOff * 0.5, vec2(0.002), vec2(0.998));
    vec3 colLens = texture(u_heroBgTex, lensTexUV).rgb;
    float behindRing = 1.0 - smoothstep(ringDepth - 0.04, ringDepth + 0.02, bgDepth);
    float lensBlend = smoothstep(0.015, 0.28, dphi) * behindRing * (1.0 - smoothstep(1.65, 2.55, totalBend) * 0.35) * mix(1.0, 0.55, u_dayMix) * gravIn;
    lightCol = mix(colBase, colLens, clamp(lensBlend + rimBand, 0.0, 1.0));
  } else {
    float gY = smoothstep(0.0, 0.7, scrUVBase.y);
    lightCol = mix(vec3(0.84, 0.835, 0.82), vec3(0.95, 0.948, 0.935), gY);
  }

  // Depth-derived 3D terrain normal + unified skylight L_key + analytic soft ring shadow draped over undulating ridges!
  if (u_dayMix > 0.01 && bgDepth > 0.04) {
    vec2 eps = vec2(2.2 / 1344.0, 2.2 / 756.0);
    float dL = texture(u_bgDepthTex, clamp(pTexUV - vec2(eps.x, 0.0), vec2(0.002), vec2(0.998))).r;
    float dR = texture(u_bgDepthTex, clamp(pTexUV + vec2(eps.x, 0.0), vec2(0.002), vec2(0.998))).r;
    float dU = texture(u_bgDepthTex, clamp(pTexUV - vec2(0.0, eps.y), vec2(0.002), vec2(0.998))).r;
    float dD = texture(u_bgDepthTex, clamp(pTexUV + vec2(0.0, eps.y), vec2(0.002), vec2(0.998))).r;
    vec3 nTerrain = normalize(vec3((dL - dR) * 6.5, (dD - dU) * 6.5, 0.45));
    vec3 lKey = normalize(vec3(-0.42, 0.86, 0.28));
    float slopeLit = clamp(dot(nTerrain, lKey) * 0.5 + 0.5, 0.25, 1.0);

    // Physical overcast hemispherical Contact AO shadow pool draped across mid-ground valley & adjacent basalt ridges (desktop grounded only)
    float dxSh = (scrUVBase.x - (bhCenterUV.x + 0.015)) * viewAspect;
    float dySh = (scrUVBase.y - (u_groundY - 0.015));
    float ringShWide = exp(-(dxSh * dxSh) / (0.36 * 0.36) - (dySh * dySh) / (0.14 * 0.14));
    float ringShCore = exp(-(dxSh * dxSh) / (0.19 * 0.19) - (dySh * dySh) / (0.065 * 0.065));
    float ringSh = clamp(ringShWide * 0.62 + ringShCore * 0.58, 0.0, 1.0);
    float depthBand = smoothstep(0.05, 0.22, bgDepth) * (1.0 - smoothstep(0.55, 0.88, bgDepth) * 0.55);
    lightCol *= (1.0 - 0.48 * ringSh * depthBand * (0.62 + 0.38 * slopeLit) * u_dayMix * (1.0 - u_isNarrow));
  }

  // Deep-space micro-dot lattice used in dark void state AND while waiting inside deep space before wormhole exit
  float pat = 0.0;
  if (worldVis < 0.99) {
    float tWall = (dirOut.z < -0.10) ? ((-1.32 - posOut.z) / dirOut.z) : -1.0;
    vec2 wp = (tWall > 0.0) ? (posOut + dirOut * tWall).xy : vec2(100.0);
    vec2 wpSample = wp;
    if (tWall > 0.0) {
      // A fixed twist near the hole (lensing), never a time-driven one: an angle that grew with u_time
      // wound the lattice into fine rings within minutes and then blurred it (fwidth blew up).
      if (b < rGrav) {
        float dragAng = -0.65 * gravW * gravW;
        float cDr = cos(dragAng), sDr = sin(dragAng);
        wpSample = mat2(cDr, -sDr, sDr, cDr) * wpSample;
      }
      // Slow drift, wrapped to one lattice cell (a shift by whole cells draws the same lattice).
      wpSample += u_dotDrift;
    }
    vec2 g = wpSample / (0.21 * u_dotScale);
    vec2 fw = clamp(fwidth(g), vec2(0.003), vec2(0.42));
    if (tWall > 0.0) {
      float fwm = max(fw.x, fw.y);
      vec2 f = fract(g + 0.5) - 0.5;
      float dist = length(f);
      const float rad = 0.050;
      float dotM = 1.0 - smoothstep(rad, rad + fwm * 1.30 + 0.010, dist);
      float aaFade = 1.0 - smoothstep(0.22, 0.42, fwm);
      float toward = smoothstep(0.10, 0.42, -dirOut.z);
      float bendClean = 1.0 - smoothstep(1.38, 2.35, totalBend);
      float localGrav = exp(-b * b * 1.95) * (0.22 + 1.35 * smoothstep(0.02, 0.48, totalBend));
      pat = dotM * aaFade * toward * bendClean * localGrav;
    }
  }

  // Daylight feathered gravitational dark core -> crisp pitch-black event horizon in deep space
  float dayFogFactor = worldVis;
  float tPr = (b - (bCrit + 0.010)) / 0.010;
  float photonRing = exp(-tPr * tPr) * (1.0 - horizonCov);

  // Soft concentric refraction halo around the dark core while it forms (absent in settled daylight)
  float tH1 = (b - bCrit * 1.75) / (bCrit * 0.58);
  float tH2 = (b - bCrit * 2.45) / (bCrit * 0.85);
  float halo1 = exp(-tH1 * tH1);
  float halo2 = exp(-tH2 * tH2);
  lightCol *= (1.0 - (0.08 * halo1 + 0.03 * halo2) * gravIn);

  // Deep space state (#060608) with faint gravitational micro-dust & curved Einstein arcs
  vec3 darkCol = vec3(0.0235, 0.0235, 0.0314);
  float deepGlow = exp(-b * b * 2.6) * 0.018;
  darkCol += vec3(0.76, 0.79, 0.86) * deepGlow;
  darkCol += vec3(0.58, 0.61, 0.68) * clamp(pat * 0.85, 0.0, 0.82);
  darkCol += vec3(0.24, 0.26, 0.30) * photonRing * 0.48;
  // Blend deep space (World A) and daylight basalt valley (World B)
  vec3 col = mix(darkCol, lightCol, worldVis);

  // Ultra-restrained gravitational lensing rim along expanding deep-void wavefront
  col += vec3(0.36, 0.38, 0.44) * rimBand * 0.28;

  // No core in settled daylight -> feathered dark core as the void opens -> crisp pitch-black event horizon in deep void
  float featheredCore = exp(-pow(b / (bCrit * 0.88), 3.1)) * gravIn;
  float coreMask = mix(horizonCov, featheredCore, dayFogFactor);
  vec3 coreDark = vec3(0.004, 0.004, 0.006);
  vec3 coreLight = mix(vec3(0.055, 0.057, 0.062), vec3(0.875, 0.872, 0.856), 0.26); // ~rgb(66-72) aerial-hazed distant gravity core
  vec3 coreCol = mix(coreDark, coreLight, dayFogFactor);
  col = mix(col, coreCol, clamp(coreMask, 0.0, 1.0));

  fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}`;

// ============================================================================
// PASS 2: EXACT LOCKED v18.0 PURE DEEP VELVET MATTE OBSIDIAN SHADING
// 100% Homogeneous Velvet Matte (Oren-Nayar 0.84, ZERO clearcoat, ZERO glossy streaks!)
// ============================================================================
const SCULP_SHADE_COMMON = `
vec3 sampleStudioEnv(vec3 rd, float rough) {
  vec3 d = normalize(rd);
  vec2 uv = vec2(atan(d.z, d.x) * 0.15915494 + 0.5, asin(clamp(d.y, -1.0, 1.0)) * 0.31830989 + 0.5);
  vec3 c = textureLod(u_envTex, uv, clamp(rough * 6.8, 0.0, 7.0)).rgb;
  if (u_envHdr < 0.5) c = c / max(vec3(1.0) - c, vec3(0.06));
  return max(c, vec3(0.0));
}
float orenNayar(vec3 n, vec3 v, vec3 l, float rough) {
  float ndl = max(dot(n, l), 0.0);
  if (ndl <= 0.0) return 0.0;
  float ndv = max(dot(n, v), 0.0);
  float s2 = rough * rough;
  float A = 1.0 - 0.5 * s2 / (s2 + 0.33);
  float B = 0.45 * s2 / (s2 + 0.09);
  vec3 lp = l - n * ndl;
  vec3 vp = v - n * ndv;
  float cosPhi = max(dot(normalize(lp + vec3(1e-5)), normalize(vp + vec3(1e-5))), 0.0);
  float sinA = sqrt(max(1.0 - min(ndl, ndv) * min(ndl, ndv), 0.0));
  float tanB = sqrt(max(1.0 - max(ndl, ndv) * max(ndl, ndv), 0.0)) / max(max(ndl, ndv), 0.01);
  return ndl * (A + B * cosPhi * sinA * tanB);
}
// 3D local-space procedural volcanic basalt micro-relief (rigidly locked to sculpture local coords!)
float hash31(vec3 p) {
  p = fract(p * vec3(443.897, 441.423, 437.195));
  p += dot(p, p.yzx + 19.19);
  return fract((p.x + p.y) * p.z);
}
float noise3D(vec3 p) {
  vec3 i = floor(p), f = fract(p);
  f = f * f * (3.0 - 2.0 * f);
  return mix(
    mix(mix(hash31(i), hash31(i + vec3(1,0,0)), f.x), mix(hash31(i + vec3(0,1,0)), hash31(i + vec3(1,1,0)), f.x), f.y),
    mix(mix(hash31(i + vec3(0,0,1)), hash31(i + vec3(1,0,1)), f.x), mix(hash31(i + vec3(0,1,1)), hash31(i + vec3(1,1,1)), f.x), f.y),
    f.z
  );
}
float basaltStoneFbm3(vec3 p) {
  float v = 0.55 * noise3D(p * 14.0);
  v += 0.30 * noise3D(p * 34.0 + vec3(7.3, 2.1, 5.9));
  v += 0.15 * noise3D(p * 78.0 + vec3(13.1, 11.7, 3.4));
  return v;
}

vec3 shadeVelvetMatteObsidian(vec3 p, vec3 n, vec3 rd, float ao, float stoneGrain, float dayMix) {
  vec3 v = -rd;
  float ndv = clamp(dot(n, v), 0.0, 1.0);
  float gobo = mix(0.35 + 0.65 * slitGoboMask(p, u_light, u_slitMix), 1.0, dayMix);

  vec3 lKey  = normalize(mix(vec3(-1.15, 4.10, 2.55), vec3(-1.45, 3.85, 1.95), dayMix));
  vec3 lRimL = normalize(vec3(-5.80, 2.15, -1.75));
  vec3 lRimR = normalize(vec3( 5.60, 1.90, -2.10));
  vec3 lCur  = normalize(vec3(u_light.x * 4.0 - 0.6, 3.1 - u_light.y * 1.8, 2.7));

  float dKey  = orenNayar(n, v, lKey,  0.84);
  float dRimL = orenNayar(n, v, lRimL, 0.84);
  float dRimR = orenNayar(n, v, lRimR, 0.84);
  float dCur  = orenNayar(n, v, lCur,  0.84);

  vec3 envDiff = min(sampleStudioEnv(n, 0.96), vec3(1.15));
  float rimSheen = pow4(1.0 - ndv);

  // Subtle +/-9% matte volcanic basalt micro-albedo variation in daylight (zero clearcoat!)
  float grainMod = mix(1.0, 0.91 + 0.18 * stoneGrain, dayMix);
  vec3 alb = vec3(0.014, 0.015, 0.017) * grainMod;

  // Dark studio shading (exact locked v18.0)
  vec3 colDark = alb * (dKey * 1.48 * gobo + dRimL * 1.32 + dRimR * 0.42 + dCur * 0.42 * gobo);
  colDark += envDiff * alb * 0.11;
  colDark += vec3(0.022, 0.023, 0.026) * rimSheen * (0.28 + 0.72 * max(n.y, 0.0));

  // Daylight overcast outdoor hemispherical Sky-vs-Ground high-contrast lighting (Look-Dev parity!):
  // Upward-facing bevels catch bright pale overcast sky (~90-130 sRGB); downward & recessed faces stay deep matte obsidian (~22-38 sRGB)!
  float skyHemi = smoothstep(-0.18, 0.88, n.y);
  float topBevel = pow(max(n.y, 0.0), 1.65);
  vec3 skyTint = vec3(1.02, 1.01, 0.98);
  vec3 colDay = alb * skyTint * (dKey * 3.15 + dRimL * 1.65 + dRimR * 0.55 + dCur * 0.35);
  colDay += vec3(0.075, 0.074, 0.072) * skyHemi * skyHemi * grainMod;
  colDay += vec3(0.088, 0.087, 0.084) * topBevel * (0.45 + 0.55 * dKey) * grainMod;
  // Dark basalt ground bounce from below (keeps undersides deep & grounded)
  colDay += vec3(0.004, 0.0045, 0.005) * (1.0 - skyHemi);
  // Soft atmospheric sky-light grazing wrap along sky-facing edges
  float skyWrap = pow(1.0 - ndv, 3.6) * smoothstep(-0.15, 0.65, n.y);
  colDay += vec3(0.052, 0.051, 0.049) * skyWrap;

  vec3 col = mix(colDark, colDay, dayMix);
  return col * ao;
}
`;

const FS_SCULP_PION = `#version 300 es
precision highp float;
in vec2 v_uv;
layout(location = 0) out vec4 outColor;
layout(location = 1) out vec2 outMotion;
uniform sampler2D u_envTex;
uniform float u_envHdr;
uniform vec2 u_res;
uniform vec2 u_offset;
uniform float u_zoom;
uniform vec2 u_prevShift;
uniform float u_prevZoom;
uniform mat3 u_rotMat;
uniform mat3 u_invRotMat;
uniform mat3 u_prevInvRotMat;
uniform vec2 u_twistCS;
uniform vec2 u_j0;
uniform int u_zero;
uniform float u_dayMix;
uniform vec2 u_light;
uniform float u_slitMix;
${SHARED_MATH}
${SCULP_SHADE_COMMON}

float sdChamferSquare2D(vec2 p, float b, float ch, float k) {
  vec2 q = abs(p);
  float box = smax(q.x, q.y, k) - b;
  float diag = (q.x + q.y - (2.0 * b - ch)) * 0.70710678;
  float sq = smax(box, diag, k) - 0.002;
  float env = length(p) - (b + 0.024);
  return smax(sq, env, 0.0035);
}
float mapLocal(vec3 q) {
  float r = length(q.xz);
  vec2 t = vec2(r - 0.88, q.y);
  float rTube = length(t);
  if (rTube > 0.255) return rTube - 0.222;
  float invR = 1.0 / max(r, 1e-6);
  float ca = q.x * invR, sa = q.z * invR;
  float c = ca * u_twistCS.x - sa * u_twistCS.y;
  float s = sa * u_twistCS.x + ca * u_twistCS.y;
  vec2 rt = vec2(c * t.x + s * t.y, -s * t.x + c * t.y);
  return sdChamferSquare2D(rt, 0.195, 0.036, 0.0035) * 0.72;
}
float pionDeflect(float b) {
  const float Rs = 0.044, bc = 0.11364;
  float w = 1.0 - smoothstep(0.32, 0.64, b);
  float x = max((b - bc) / Rs, 0.015);
  float invB = Rs / max(b, bc);
  return max(0.0, w * (1.0453 * log(1.0 + 0.60 / x) + 0.80743 * invB + 4.34418 * invB * invB));
}

void main() {
  float minDim = min(u_res.x, u_res.y);
  vec2 base = (gl_FragCoord.xy - 0.5 * u_res) / minDim;
  vec2 anchorScreen = u_offset + u_light * vec2(-0.042, 0.030);
  vec2 shift = anchorScreen * vec2(u_res.x / minDim, 1.0) * 0.5;
  vec2 p = (base - shift) / u_zoom + (u_j0 / minDim) / u_zoom;

  vec3 ro = vec3(0.0, 0.22, 8.45);
  vec3 ww = normalize(vec3(0.0, -0.07, 0.0) - ro);
  vec3 uu = normalize(cross(ww, vec3(0.0, 1.0, 0.0)));
  vec3 vv = cross(uu, ww);
  vec3 rd = normalize(p.x * uu + p.y * vv + 2.62 * ww);
  float pxScale = 1.0 / (minDim * u_zoom * 2.62);

  vec2 sph = intersectSphere(ro, rd, 1.24);
  if (sph.y < 0.0) discard;

  const float rGrav = 0.64, bCrit = 0.11364;
  vec2 sphG = intersectSphere(ro, rd, rGrav);
  vec3 roL = u_rotMat * ro;
  vec3 rdL = u_rotMat * rd;

  bool hit = false;
  bool lensedHit = false;
  vec3 hitLp = vec3(0.0);
  vec3 hitDir = rd;
  float alpha = 0.0;

  float bestRatio = 1.0, edgeD = 0.0;
  vec3 edgeLp = vec3(0.0);

  float t = max(0.0, sph.x);
  float tStop = (sphG.y > 0.0) ? max(t, sphG.x) : sph.y;
  float prevT = t, prevD = 1e5;
  for (int i = u_zero; i < 124; i++) {
    if (t >= tStop) break;
    vec3 ql = roL + rdL * t;
    float d = mapLocal(ql);
    float pxW = t * pxScale * 1.85;
    if (d < max(0.00045, pxW * 0.24)) {
      float tMid = 0.5 * (prevT + t);
      if (mapLocal(roL + rdL * tMid) < 0.0) t = tMid;
      hitLp = roL + rdL * t; alpha = 1.0; hit = true;
      break;
    }
    if (d < pxW) {
      float r0 = d / pxW;
      if (r0 < bestRatio) { bestRatio = r0; edgeD = d; edgeLp = ql; }
    }
    prevT = t; prevD = d;
    t += d;
  }

  // Secondary lensed back-arc ONLY in deep space (eliminates hard sticker-like black ring around daylight feathered black hole!)
  if (!hit && sphG.y > 0.0 && u_dayMix < 0.80) {
    float tClosest = -dot(ro, rd);
    vec3 pClosest = ro + rd * tClosest;
    float b = length(pClosest);
    float fwB = pxScale * 8.45 * 1.15;
    float horizonCov = 1.0 - smoothstep(bCrit - fwB * 0.80, bCrit + fwB * 0.80, b);
    if (horizonCov < 0.995) {
      float bSafe = max(b, bCrit + 0.0028);
      float dphi = pionDeflect(bSafe);
      vec3 ePerp = pClosest / max(b, 1e-6);
      float cd = cos(dphi), sd = sin(dphi);
      vec3 dirOut = cd * rd - sd * ePerp;
      vec3 perpOut = cd * ePerp + sd * rd;
      float zStart = sqrt(max(rGrav * rGrav - bSafe * bSafe, 0.0));
      vec3 posStart = bSafe * perpOut + zStart * dirOut;

      vec3 eRoL = u_rotMat * posStart;
      vec3 eRdL = u_rotMat * dirOut;
      float et = 0.0, prevEt = 0.0;
      float bBestRatio = 1.0, bEdgeD = 0.0;
      vec3 bEdgeLp = vec3(0.0);
      for (int j = u_zero; j < 84; j++) {
        vec3 ql = eRoL + eRdL * et;
        float d = mapLocal(ql);
        float pxW = (8.45 + et) * pxScale * 1.15;
        if (d < max(0.00045, pxW * 0.28)) {
          float tMid = 0.5 * (prevEt + et);
          if (mapLocal(eRoL + eRdL * tMid) < 0.0) et = tMid;
          hitLp = eRoL + eRdL * et; hitDir = dirOut;
          alpha = 1.0 - horizonCov; hit = true; lensedHit = true;
          break;
        }
        if (d < pxW) {
          float r0 = d / pxW;
          if (r0 < bBestRatio) { bBestRatio = r0; bEdgeD = d; bEdgeLp = ql; }
        }
        prevEt = et; et += d;
        if (et > 2.6) break;
      }
      if (!hit && bBestRatio < 0.999) {
        hitLp = bEdgeLp; hitDir = dirOut;
        alpha = smoothstep(1.0, 0.0, bBestRatio) * (1.0 - horizonCov);
        edgeD = bEdgeD; lensedHit = true;
      }
    }
  }

  if (!hit && bestRatio < 0.999) {
    float frontAlpha = smoothstep(1.0, 0.0, bestRatio);
    if (frontAlpha >= alpha) { hitLp = edgeLp; hitDir = rd; alpha = frontAlpha; lensedHit = false; }
  }
  if (alpha <= 0.002) discard;

  vec3 nl = vec3(0.0);
  for (int i = u_zero; i < 4; i++) {
    vec3 e = 0.5773 * (2.0 * vec3((((i + 3) >> 1) & 1), ((i >> 1) & 1), (i & 1)) - 1.0);
    nl += e * mapLocal(hitLp + e * 0.00045);
  }
  nl = normalize(nl);
  if (!hit) hitLp -= nl * edgeD;

  vec3 n = normalize(u_invRotMat * nl);
  vec3 wp = u_invRotMat * hitLp;
  float effDayMix = u_dayMix;

  // Rigid 3D local-space volcanic basalt micro-relief (normal perturbation + micro-albedo grain in daylight)
  float stoneGrain = 0.5;
  if (effDayMix > 0.01) {
    stoneGrain = basaltStoneFbm3(hitLp);
    float epsN = 0.006;
    float gx = basaltStoneFbm3(hitLp + vec3(epsN, 0.0, 0.0)) - stoneGrain;
    float gy = basaltStoneFbm3(hitLp + vec3(0.0, epsN, 0.0)) - stoneGrain;
    float gz = basaltStoneFbm3(hitLp + vec3(0.0, 0.0, epsN)) - stoneGrain;
    vec3 bumpW = u_invRotMat * vec3(gx, gy, gz);
    n = normalize(n - bumpW * (0.042 * effDayMix));
  }

  float ao = 0.0, sc = 1.0;
  for (int i = u_zero + 1; i <= 5; i++) {
    float h = 0.022 + 0.075 * float(i);
    ao += (h - mapLocal(hitLp + nl * h)) * sc;
    sc *= 0.65;
  }
  ao = clamp(1.0 - 2.45 * ao, 0.07, 1.0);

  // Grounding Contact AO on the lower sculpture arc where it embeds into the basalt valley floor
  float groundBand = (1.0 - smoothstep(-0.98, -0.10, wp.y)) * smoothstep(0.45, 0.96, effDayMix);
  float groundContactAO = mix(1.0, 0.26, groundBand * (0.68 + 0.32 * (1.0 - clamp(n.y * 0.5 + 0.5, 0.0, 1.0))));
  vec3 lin = shadeVelvetMatteObsidian(wp, n, hitDir, ao * groundContactAO, stoneGrain, effDayMix);
  vec3 toned = agxTone(lin, effDayMix);
  // Multi-km valley aerial perspective + grazing overcast atmospheric rim wrap (eliminates hard CG black outline)
  if (effDayMix > 0.005) {
    float dayHazeFade = smoothstep(0.45, 0.96, effDayMix);
    float elevT = clamp((wp.y + 1.05) / 2.1, 0.0, 1.0);
    float distFog = mix(0.22, 0.16, elevT) * (1.0 - 0.82 * groundBand) * dayHazeFade;
    float ndvRim = clamp(dot(n, -hitDir), 0.0, 1.0);
    float rimWrap = pow(1.0 - ndvRim, 3.2) * dayHazeFade * (1.0 - 0.55 * groundBand);
    toned = mix(toned, vec3(0.875, 0.872, 0.856), clamp(distFog + rimWrap * 0.22, 0.0, 0.42));
  }
  outColor = vec4(toned, alpha);

  if (lensedHit) {
    outMotion = vec2(2.0, 2.0);
  } else {
    vec3 prevWp = u_prevInvRotMat * hitLp;
    vec3 dPrev = prevWp - ro;
    float zPrev = max(dot(dPrev, ww), 0.1);
    vec2 pPrev = vec2(dot(dPrev, uu), dot(dPrev, vv)) * (2.62 / zPrev);
    vec2 prevUV = (pPrev * u_prevZoom + u_prevShift) * (minDim / u_res) + 0.5;
    outMotion = prevUV - (gl_FragCoord.xy / u_res);
  }
}`;

// ============================================================================
// PASS 3: ZERO-GHOSTING ThreeRT-GRADE TAAU AT FULL NATIVE 2x RETINA
// ============================================================================
const FS_TAAU = `#version 300 es
precision highp float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_bgTex;
uniform sampler2D u_sculpTex;
uniform sampler2D u_motionTex;
uniform sampler2D u_histTex;
uniform vec2 u_traceRes;
uniform vec2 u_capRes;
uniform vec2 u_outRes;
uniform vec4 u_sculpRectUV;
uniform vec2 u_j0;
uniform float u_reset;
uniform float u_moving;

vec3 rgbToYCoCg(vec3 c) {
  return vec3(0.25 * c.r + 0.5 * c.g + 0.25 * c.b, 0.5 * c.r - 0.5 * c.b, -0.25 * c.r + 0.5 * c.g - 0.25 * c.b);
}
vec3 yCoCgToRgb(vec3 c) {
  float tmp = c.x - c.z;
  return clamp(vec3(tmp + c.y, c.x + c.z, tmp - c.y), 0.0, 1.0);
}

vec4 sampleHistoryCatmullRom5(vec2 uv) {
  vec2 pos = uv * u_outRes;
  vec2 tc1 = floor(pos - 0.5) + 0.5;
  vec2 f = pos - tc1;
  vec2 f2 = f * f, f3 = f2 * f;
  vec2 w0 = f2 - 0.5 * (f3 + f);
  vec2 w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
  vec2 w3 = 0.5 * (f3 - f2);
  vec2 w2 = 1.0 - w0 - w1 - w3;
  vec2 w12 = w1 + w2;
  vec2 invOut = 1.0 / u_outRes;
  vec2 tc0 = clamp((tc1 - 1.0) * invOut, invOut * 0.5, 1.0 - invOut * 0.5);
  vec2 tc3 = clamp((tc1 + 2.0) * invOut, invOut * 0.5, 1.0 - invOut * 0.5);
  vec2 tc12 = clamp((tc1 + w2 / max(w12, vec2(1e-5))) * invOut, invOut * 0.5, 1.0 - invOut * 0.5);
  vec4 s =
    texture(u_histTex, vec2(tc12.x, tc0.y))  * (w12.x * w0.y) +
    texture(u_histTex, vec2(tc0.x,  tc12.y)) * (w0.x  * w12.y) +
    texture(u_histTex, vec2(tc12.x, tc12.y)) * (w12.x * w12.y) +
    texture(u_histTex, vec2(tc3.x,  tc12.y)) * (w3.x  * w12.y) +
    texture(u_histTex, vec2(tc12.x, tc3.y))  * (w12.x * w3.y);
  float wSum = w12.x * (w0.y + w12.y + w3.y) + (w0.x + w3.x) * w12.y;
  return clamp(s / max(wSum, 1e-5), vec4(0.0), vec4(1.0));
}

vec4 shadeBgPixel(vec2 uvScale, vec2 maxBgUV) {
  vec2 jBg = (u_moving > 0.5) ? vec2(0.0) : (u_j0 / u_traceRes);
  vec2 bgUV = clamp((v_uv - jBg) * uvScale, vec2(0.5) / u_capRes, maxBgUV);
  vec3 curBg = texture(u_bgTex, bgUV).rgb;
  if (u_moving > 0.5 || u_reset > 0.5) {
    return vec4(curBg, 1.0 / 16.0);
  }
  vec4 histBg = texelFetch(u_histTex, ivec2(gl_FragCoord.xy), 0);
  float nBg = min(histBg.a * 16.0 + 1.0, 16.0);
  return vec4(mix(histBg.rgb, curBg, 1.0 / nBg), nBg / 16.0);
}

void main() {
  vec2 uvScale = u_traceRes / u_capRes;
  vec2 maxBgUV = (u_traceRes - 0.5) / u_capRes;
  bool inSculp = v_uv.x >= u_sculpRectUV.x && v_uv.x <= u_sculpRectUV.z &&
                 v_uv.y >= u_sculpRectUV.y && v_uv.y <= u_sculpRectUV.w;

  if (!inSculp) {
    fragColor = shadeBgPixel(uvScale, maxBgUV);
    return;
  }

  ivec2 maxTc = ivec2(u_traceRes) - 1;
  vec2 up = u_outRes / max(u_traceRes, vec2(1.0));
  vec2 rc = (gl_FragCoord.xy / up) - 0.5 - u_j0;
  ivec2 bc = clamp(ivec2(floor(rc + 0.5)), ivec2(0), maxTc);

  const ivec2 offs[5] = ivec2[5](ivec2(0,0), ivec2(-1,0), ivec2(1,0), ivec2(0,-1), ivec2(0,1));
  vec3 sum = vec3(0.0);
  float wsum = 0.0;
  vec3 m1 = vec3(0.0), m2 = vec3(0.0);
  vec3 cMin = vec3(1e10), cMax = vec3(-1e10);
  vec2 bestVel = vec2(2.0, 2.0);
  float bestAlpha = 0.0;

  for (int k = 0; k < 5; k++) {
    ivec2 q = clamp(bc + offs[k], ivec2(0), maxTc);
    vec2 d = (vec2(q) - rc) * up;
    float wt = exp(-2.15 * dot(d, d));
    vec3 bg = texelFetch(u_bgTex, q, 0).rgb;
    vec4 sc = texelFetch(u_sculpTex, q, 0);
    vec3 c = mix(bg, sc.rgb, sc.a);
    sum += c * wt;
    wsum += wt;
    vec3 yc = rgbToYCoCg(c);
    m1 += yc;
    m2 += yc * yc;
    cMin = min(cMin, yc);
    cMax = max(cMax, yc);
    if (sc.a > bestAlpha) {
      bestAlpha = sc.a;
      bestVel = texelFetch(u_motionTex, q, 0).rg;
    }
  }

  if (bestAlpha < 0.002) {
    fragColor = shadeBgPixel(uvScale, maxBgUV);
    return;
  }

  vec3 cur = sum / max(wsum, 1e-6);
  if (u_reset > 0.5) {
    fragColor = vec4(cur, 1.0 / 16.0);
    return;
  }

  if (u_moving < 0.5) {
    vec4 hist = texelFetch(u_histTex, ivec2(gl_FragCoord.xy), 0);
    float n = min(hist.a * 16.0 + 1.0, 16.0);
    fragColor = vec4(mix(hist.rgb, cur, 1.0 / n), n / 16.0);
    return;
  }

  vec2 prevUV = v_uv + bestVel;
  if (abs(bestVel.x) > 1.0 || abs(bestVel.y) > 1.0 ||
      prevUV.x <= 0.001 || prevUV.x >= 0.999 || prevUV.y <= 0.001 || prevUV.y >= 0.999) {
    fragColor = vec4(cur, 1.0 / 16.0);
    return;
  }

  float velPx = length(bestVel * u_outRes);
  vec4 hist = (velPx < 0.02) ? texelFetch(u_histTex, ivec2(gl_FragCoord.xy), 0) : sampleHistoryCatmullRom5(prevUV);

  vec3 mean = m1 * 0.2;
  vec3 sigma = sqrt(max(m2 * 0.2 - mean * mean, vec3(0.0)));
  float speedT = clamp(velPx / 20.0, 0.0, 1.0);
  float gamma = mix(1.05, 0.65, speedT);
  vec3 boxMin = max(cMin, mean - gamma * sigma);
  vec3 boxMax = min(cMax, mean + gamma * sigma);
  vec3 hClamped = yCoCgToRgb(clamp(rgbToYCoCg(hist.rgb), boxMin, boxMax));

  float lumaDiff = abs(dot(cur - hClamped, vec3(0.299, 0.587, 0.114)));
  float alpha = clamp(mix(0.16, 0.64, speedT) + lumaDiff * 2.2, 0.15, 0.88);
  float nextN = mix(min(hist.a * 16.0 + 1.0, 6.0), 1.0, speedT);
  fragColor = vec4(mix(hClamped, cur, alpha), nextN / 16.0);
}`;

// ============================================================================
// PASS 4: SCULPTURE-SCOPED RCAS + INTER-LAYER VALLEY MIST + 2.5D DEPTH FOREGROUND OCCLUSION
// True 4-layer VFX depth: Far Mountains -> Giant Obsidian Ring (0.62) -> Valley Mist -> Foreground Basalt Cliff (0.68-1.0)
// ============================================================================
const FS_RCAS = `#version 300 es
precision highp float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_tex;
uniform sampler2D u_heroBgTex;
uniform sampler2D u_bgDepthTex;
uniform sampler2D u_sculpTex;
uniform sampler2D u_cliffTex;
uniform float u_heroBgReady;
uniform float u_heroBgAspect;
uniform vec2 u_res;
uniform vec2 u_sculpScale;
uniform vec4 u_sculpRectUV;
uniform float u_sharp;
uniform float u_dayMix;
uniform float u_voidOpen;
uniform float u_time;
uniform vec2 u_bhCenterUV;
uniform vec2 u_light;
uniform float u_swFast;
uniform float u_groundY;
uniform float u_isNarrow;

float rcasLuma(vec3 c) { return c.g + 0.5 * (c.r + c.b); }
float ignDither(vec2 p) { return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715)))) - 0.5; }
float mHash(vec2 p) {
  p = fract(p * vec2(127.1, 311.7));
  p += dot(p, p + 34.5);
  return fract(p.x * p.y);
}
float mNoise(vec2 p) {
  vec2 i = floor(p), f = fract(p);
  f = f * f * (3.0 - 2.0 * f);
  return mix(
    mix(mHash(i), mHash(i + vec2(1.0, 0.0)), f.x),
    mix(mHash(i + vec2(0.0, 1.0)), mHash(i + vec2(1.0, 1.0)), f.x),
    f.y
  );
}
float mFbm(vec2 p) {
  float v = 0.0, a = 0.5;
  mat2 rot = mat2(0.80, -0.60, 0.60, 0.80);
  for (int i = 0; i < 4; i++) {
    v += a * mNoise(p);
    p = rot * p * 2.04 + vec2(11.3, 7.1);
    a *= 0.5;
  }
  return v;
}
vec2 coverUVRcas(vec2 scrUV, float viewAspect, float imgAspect) {
  vec2 uv = scrUV;
  if (viewAspect > imgAspect) {
    float sc = imgAspect / viewAspect;
    uv.y = uv.y * sc;
  } else {
    float sc = viewAspect / imgAspect;
    uv.x = (uv.x - 0.5) * sc + 0.5;
    uv.y = clamp(uv.y * 0.92 + 0.08, 0.0, 1.0);
  }
  return vec2(clamp(uv.x, 0.002, 0.998), clamp(1.0 - uv.y, 0.002, 0.998));
}
float sampleCliffY(float u) {
  float fx = clamp(u, 0.0, 1.0) * 1343.0;
  int i0 = int(floor(fx));
  int i1 = min(i0 + 1, 1343);
  vec2 c0 = texelFetch(u_cliffTex, ivec2(i0, 0), 0).rg;
  vec2 c1 = texelFetch(u_cliffTex, ivec2(i1, 0), 0).rg;
  float y0 = (c0.r * 255.0 * 256.0 + c0.g * 255.0) / 65535.0;
  float y1 = (c1.r * 255.0 * 256.0 + c1.g * 255.0) / 65535.0;
  return mix(y0, y1, fract(fx));
}

void main() {
  ivec2 p = ivec2(gl_FragCoord.xy);
  ivec2 hiIdx = ivec2(u_res) - 1;
  vec3 e = texelFetch(u_tex, clamp(p, ivec2(0), hiIdx), 0).rgb;
  vec3 col = e;
  bool inSculp = v_uv.x >= u_sculpRectUV.x && v_uv.x <= u_sculpRectUV.z &&
                 v_uv.y >= u_sculpRectUV.y && v_uv.y <= u_sculpRectUV.w;

  // Precompute daylight visibility & depth
  float viewAspect = u_res.x / max(u_res.y, 1.0);
  bool isPortrait = viewAspect < 0.85;
  vec2 dC = (v_uv - u_bhCenterUV) * vec2(viewAspect, 1.0);
  float rScreen = length(dC);

  float dayVis = 0.0;
  float bgDepth = 0.0;
  float dSmooth = 0.0;
  float dGrad = 0.0;
  vec2 pTexUV = vec2(0.5);
  if (u_dayMix > 0.005) {
    float maxCorner = length(vec2(max(u_bhCenterUV.x, 1.0 - u_bhCenterUV.x) * viewAspect, max(u_bhCenterUV.y, 1.0 - u_bhCenterUV.y))) + 0.18;
    float vo = clamp(u_voidOpen, 0.0, 1.0);
    float voEase = vo * vo * (3.0 - 2.0 * vo);
    float voidR = mix(0.0, maxCorner, voEase);
    float edgeW = mix(0.035, 0.11, sin(vo * 3.14159265));
    float voidMask = (1.0 - smoothstep(voidR - edgeW, voidR + edgeW * 0.65, rScreen)) * smoothstep(0.0, 0.05, vo);
    dayVis = u_dayMix * (1.0 - voidMask);
    if (dayVis > 0.005 && u_heroBgReady > 0.5) {
      vec2 baseTexUV = coverUVRcas(v_uv, viewAspect, u_heroBgAspect);
      vec2 dEps = vec2(1.25 / 1344.0, 1.25 / 756.0);
      float dC0 = texture(u_bgDepthTex, baseTexUV).r;
      float dL0 = texture(u_bgDepthTex, clamp(baseTexUV - vec2(dEps.x, 0.0), vec2(0.002), vec2(0.998))).r;
      float dR0 = texture(u_bgDepthTex, clamp(baseTexUV + vec2(dEps.x, 0.0), vec2(0.002), vec2(0.998))).r;
      float dU0 = texture(u_bgDepthTex, clamp(baseTexUV - vec2(0.0, dEps.y), vec2(0.002), vec2(0.998))).r;
      float dD0 = texture(u_bgDepthTex, clamp(baseTexUV + vec2(0.0, dEps.y), vec2(0.002), vec2(0.998))).r;
      float dPre = (dC0 * 2.0 + dL0 + dR0 + dU0 + dD0) / 6.0;
      vec2 dlR = u_light - vec2(0.08, -0.05);
      vec2 parOff = vec2(-dlR.x * 0.006, dlR.y * 0.004) * dPre * dayVis;
      pTexUV = clamp(baseTexUV + parOff, vec2(0.002), vec2(0.998));
      bgDepth = texture(u_bgDepthTex, pTexUV).r;
      float dL = texture(u_bgDepthTex, clamp(pTexUV - vec2(dEps.x, 0.0), vec2(0.002), vec2(0.998))).r;
      float dR = texture(u_bgDepthTex, clamp(pTexUV + vec2(dEps.x, 0.0), vec2(0.002), vec2(0.998))).r;
      float dU = texture(u_bgDepthTex, clamp(pTexUV - vec2(0.0, dEps.y), vec2(0.002), vec2(0.998))).r;
      float dD = texture(u_bgDepthTex, clamp(pTexUV + vec2(0.0, dEps.y), vec2(0.002), vec2(0.998))).r;
      dSmooth = (bgDepth * 2.0 + dL + dR + dU + dD) / 6.0;
      dGrad = abs(dR - dL) + abs(dU - dD);
    }
  }

  // Measure sculpture silhouette band (1.5-2.5px) from Pass 2 alpha so we never RCAS-sharpen the ring outline
  float sculpAlphaC = 0.0;
  float sculpEdge = 0.0;
  if (inSculp && dayVis > 0.005) {
    vec2 sUV = v_uv * u_sculpScale;
    vec2 sStep = (1.55 / max(u_res, vec2(1.0))) * u_sculpScale;
    sculpAlphaC = texture(u_sculpTex, sUV).a;
    float aL = texture(u_sculpTex, sUV - vec2(sStep.x, 0.0)).a;
    float aR = texture(u_sculpTex, sUV + vec2(sStep.x, 0.0)).a;
    float aU = texture(u_sculpTex, sUV - vec2(0.0, sStep.y)).a;
    float aD = texture(u_sculpTex, sUV + vec2(0.0, sStep.y)).a;
    float aAvg = (sculpAlphaC * 2.0 + aL + aR + aU + aD) / 6.0;
    float aVar = 4.0 * aAvg * (1.0 - aAvg) + abs(sculpAlphaC - aAvg) * 1.6;
    sculpEdge = smoothstep(0.03, 0.42, aVar);
  }

  float edgeSuppress = 1.0 - smoothstep(0.04, 0.16, dGrad);
  float terrainSharp = (u_swFast < 0.5 && dayVis > 0.005 && bgDepth > 0.06)
    ? mix(0.10, 0.24, smoothstep(0.06, 0.45, bgDepth)) * dayVis * edgeSuppress
    : 0.0;
  float sculpSharp = inSculp ? (u_sharp * (1.0 - sculpEdge) * mix(1.0, edgeSuppress, smoothstep(0.14, 0.28, dSmooth) * dayVis)) : 0.0;
  float sharpAmt = (u_swFast < 0.5) ? max(sculpSharp, terrainSharp * (1.0 - sculpEdge)) : 0.0;

  if (sharpAmt > 0.01) {
    vec3 b = texelFetch(u_tex, clamp(p + ivec2( 0, -1), ivec2(0), hiIdx), 0).rgb;
    vec3 d = texelFetch(u_tex, clamp(p + ivec2(-1,  0), ivec2(0), hiIdx), 0).rgb;
    vec3 f = texelFetch(u_tex, clamp(p + ivec2( 1,  0), ivec2(0), hiIdx), 0).rgb;
    vec3 h = texelFetch(u_tex, clamp(p + ivec2( 0,  1), ivec2(0), hiIdx), 0).rgb;
    vec3 mn4 = min(min(b, d), min(f, h));
    vec3 mx4 = max(max(b, d), max(f, h));
    vec3 lo = min(mn4, e);
    vec3 hi = max(mx4, e);
    vec3 hitMin = lo / max(4.0 * mx4, vec3(1e-5));
    vec3 hitMax = (hi - 1.0) / max(4.0 * (1.0 - mn4), vec3(1e-5));
    float lim = clamp(max(max(max(-hitMin.r, hitMax.r), max(-hitMin.g, hitMax.g)), max(-hitMin.b, hitMax.b)), -0.1875, 0.0);
    float lb = rcasLuma(b), ld = rcasLuma(d), le = rcasLuma(e), lf = rcasLuma(f), lh = rcasLuma(h);
    float lr = max(max(max(lb, ld), max(lf, lh)), le) - min(min(min(lb, ld), min(lf, lh)), le);
    float nz = clamp(abs(0.25 * ((lb - le) + (ld - le) + (lf - le) + (lh - le))) / max(lr, 1e-5), 0.0, 1.0);
    float lobe = lim * sharpAmt * (1.0 - 0.5 * nz);
    vec3 delta = (b - e) + (d - e) + (f - e) + (h - e);
    col = clamp(e + delta * (lobe / (1.0 + 4.0 * lobe)), 0.0, 1.0);
  }

  // Optical lens MTF softening (~1.6px 9-tap Gaussian) + 10% sky/mist Light Wrap strictly along the sculpture silhouette
  if (sculpEdge > 0.01 && dayVis > 0.005) {
    vec2 mtfStep = 1.45 / max(u_res, vec2(1.0));
    vec3 g00 = texture(u_tex, clamp(v_uv, vec2(0.001), vec2(0.999))).rgb;
    vec3 gL  = texture(u_tex, clamp(v_uv - vec2(mtfStep.x, 0.0), vec2(0.001), vec2(0.999))).rgb;
    vec3 gR  = texture(u_tex, clamp(v_uv + vec2(mtfStep.x, 0.0), vec2(0.001), vec2(0.999))).rgb;
    vec3 gU  = texture(u_tex, clamp(v_uv - vec2(0.0, mtfStep.y), vec2(0.001), vec2(0.999))).rgb;
    vec3 gD  = texture(u_tex, clamp(v_uv + vec2(0.0, mtfStep.y), vec2(0.001), vec2(0.999))).rgb;
    vec3 gLU = texture(u_tex, clamp(v_uv + vec2(-mtfStep.x, -mtfStep.y), vec2(0.001), vec2(0.999))).rgb;
    vec3 gRU = texture(u_tex, clamp(v_uv + vec2( mtfStep.x, -mtfStep.y), vec2(0.001), vec2(0.999))).rgb;
    vec3 gLD = texture(u_tex, clamp(v_uv + vec2(-mtfStep.x,  mtfStep.y), vec2(0.001), vec2(0.999))).rgb;
    vec3 gRD = texture(u_tex, clamp(v_uv + vec2( mtfStep.x,  mtfStep.y), vec2(0.001), vec2(0.999))).rgb;
    vec3 mtfCol = g00 * 0.25 + (gL + gR + gU + gD) * 0.125 + (gLU + gRU + gLD + gRD) * 0.0625;
    col = mix(col, mtfCol, sculpEdge * 0.72 * dayVis);
    vec3 wrapSky = max(vec3(0.0), mtfCol - col);
    col += wrapSky * (0.14 * sculpEdge * sculpAlphaC * dayVis);
  }

  // 2.5D Depth-Aware Atmospheric Mist + Pixel-Accurate Foreground Basalt Cliff Occlusion
  if (dayVis > 0.005) {
    // Layer 1: Restrained domain-warped valley mist cradling the grounded base flanks
    float bandLo = isPortrait ? 0.42 : max(0.01, u_groundY - 0.05);
    float bandPeak = isPortrait ? 0.52 : (u_groundY + 0.045);
    float bandHi = isPortrait ? 0.64 : (u_groundY + 0.18);
    float vEnv = smoothstep(bandLo, bandPeak, v_uv.y) * (1.0 - smoothstep(bandPeak, bandHi, v_uv.y));

    vec2 pM = vec2(v_uv.x * viewAspect * 2.8 + u_time * 0.018, v_uv.y * 5.2);
    vec2 warp = vec2(mFbm(pM), mFbm(pM + vec2(5.2, 1.3)));
    float wispField = mFbm(pM + 1.85 * warp - vec2(u_time * 0.010, 0.0));
    float tufts = smoothstep(0.42, 0.82, wispField);

    // Concentrate wispy plumes around the left & right ring-to-valley flanks (keep center contact shadow grounded!)
    float dxFlank = (v_uv.x - u_bhCenterUV.x) * viewAspect;
    float flankMask = exp(-pow((abs(dxFlank) - 0.21) / 0.22, 2.0)) * 0.78 + exp(-pow(dxFlank / 0.36, 2.0)) * 0.18;
    float mistAlpha = vEnv * tufts * flankMask * 0.26 * dayVis;
    vec3 mistCol = mix(vec3(0.86, 0.858, 0.842), vec3(0.915, 0.912, 0.898), wispField);
    // Split valley mist: ~68% sits behind foreground basalt, ~32% (Layer 1b) drifts softly across the rock-to-ring seam
    col = mix(col, mistCol, clamp(mistAlpha * 0.68, 0.0, 0.18));

    // Layer 2: 100% Geometric 1D Basalt Cliff Heightfield (y_cliff(x)) + Nuke EdgeExtend
    // Strictly solid rock (fgAlpha === 1.0) for distInRockPx >= 3.3px (zero ring bleed-through!)
    // and pure interior basalt color along the 2.8px feathered crest (zero bright mist halo!).
    if (u_heroBgReady > 0.5 && !isPortrait) {
      float yCliff = sampleCliffY(pTexUV.x);
      float yCliffL = sampleCliffY(pTexUV.x - 2.0 / 2688.0);
      float yCliffR = sampleCliffY(pTexUV.x + 2.0 / 2688.0);
      float cliffSlope = (yCliffR - yCliffL) * (1512.0 / 4.0);
      float distInRockPx = (pTexUV.y - yCliff) * 1512.0;
      float signedDistPx = distInRockPx * inversesqrt(1.0 + cliffSlope * cliffSlope);
      float fgAlpha = smoothstep(0.5, 3.3, signedDistPx) * dayVis;

      // Subtle Ground Contact AO on the sculpture base just above the emerging rock crest (~14px band)
      if (inSculp && fgAlpha < 0.98) {
        float crestBand = smoothstep(-16.0, 1.0, signedDistPx) * (1.0 - fgAlpha);
        col *= (1.0 - 0.14 * crestBand * sculpAlphaC * dayVis * (1.0 - u_isNarrow));
      }

      if (fgAlpha > 0.002) {
        vec3 rawFgCol = textureLod(u_heroBgTex, pTexUV, 0.0).rgb;
        vec3 fgCol = rawFgCol;
        if (signedDistPx < 5.5) {
          vec3 in1 = textureLod(u_heroBgTex, vec2(pTexUV.x, clamp(yCliff + 5.0 / 1512.0, 0.002, 0.998)), 0.0).rgb;
          vec3 in2 = textureLod(u_heroBgTex, vec2(pTexUV.x, clamp(yCliff + 8.5 / 1512.0, 0.002, 0.998)), 0.0).rgb;
          vec3 fgExt = 0.6 * in1 + 0.4 * in2;
          fgCol = mix(fgExt, rawFgCol, smoothstep(3.0, 5.5, signedDistPx));
        }

        float dxSh = (v_uv.x - (u_bhCenterUV.x + 0.015)) * viewAspect;
        float dySh = (v_uv.y - (u_groundY - 0.015));
        float fgShWide = exp(-(dxSh * dxSh) / (0.36 * 0.36) - (dySh * dySh) / (0.14 * 0.14));
        float fgShCore = exp(-(dxSh * dxSh) / (0.19 * 0.19) - (dySh * dySh) / (0.065 * 0.065));
        float fgSh = clamp(fgShWide * 0.62 + fgShCore * 0.58, 0.0, 1.0);
        float midContact = 1.0 - smoothstep(0.54, 0.86, dSmooth) * 0.58;
        fgCol *= (1.0 - 0.46 * fgSh * midContact * dayVis * (1.0 - u_isNarrow));
        float midMist = mistAlpha * (1.0 - smoothstep(0.38, 0.50, dSmooth)) * 0.62;
        fgCol = mix(fgCol, mistCol, clamp(midMist, 0.0, 0.16));
        col = mix(col, fgCol, fgAlpha);
      }
    }

    // Layer 1b: ~32% ground-hugging valley mist drifting softly across the ring-to-basalt seam
    float postMist = mistAlpha * 0.34 * (1.0 - smoothstep(0.46, 0.78, dSmooth) * 0.58);
    col = mix(col, mistCol, clamp(postMist, 0.0, 0.11));

    // Native pixel-level volcanic basalt micro-grain contrast strictly on near-foreground rock (bgDepth > 0.35; 0% on sky/far ridges)
    if (u_swFast < 0.5 && u_heroBgReady > 0.5 && bgDepth > 0.35) {
      float fgRockMask = smoothstep(0.35, 0.58, bgDepth) * dayVis;
      vec2 rockUV = pTexUV * vec2(1344.0, 756.0);
      float nFine = mNoise(rockUV * 0.85) * 0.6 + mNoise(rockUV * 2.15 + vec2(17.3, 9.1)) * 0.4 - 0.5;
      float localLuma = dot(col, vec3(0.299, 0.587, 0.114));
      col *= (1.0 + nFine * 0.070 * fgRockMask * smoothstep(0.03, 0.24, localLuma));
    }
  }

  // Unified 35mm fine monochrome film grain (+/-1.6%) to seamlessly bind 3D sculpture & photographic basalt plate
  float grain = (mHash(gl_FragCoord.xy * 0.5 + fract(u_time * 0.07) * 13.0) - 0.5) * 0.032 * dayVis;
  col += vec3(grain) + ignDither(gl_FragCoord.xy) / 255.0;
  fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}`;

// ============================================================================
// PASS W1 & W2: MORRIS-THORNE 3D GEODESIC WORMHOLE TRANSIT (James & Thorne 2015)
// O. James, E. von Tunzelmann, P. Franklin & K. S. Thorne (2015), Am. J. Phys. 83, 486
// Strictly decoupled from FS_BG/FS_SCULP/FS_RCAS; temporary FBOs freed at l0 >= 22.0.
// ============================================================================
const FS_WORM_RAYS = `#version 300 es
precision highp float;
out vec4 outRay;
uniform float uL0, uRho, uA, uM, uN;
const float PI = 3.14159265;
float radius(float l) {
  float d = abs(l) - uA;
  if (d <= 0.0) return uRho;
  float x = 2.0 * d / (PI * uM);
  return uRho + uM * (x * atan(x) - 0.5 * log(1.0 + x * x));
}
float dradius(float l) {
  float d = abs(l) - uA;
  return d <= 0.0 ? 0.0 : sign(l) * (2.0 / PI) * atan(2.0 * d / (PI * uM));
}
vec3 deriv(float l, float pl, float b) {
  float r = radius(l);
  return vec3(pl, b / (r * r), b * b * dradius(l) / (r * r * r));
}
void main() {
  float psi = PI * (gl_FragCoord.x - 0.5) / (uN - 1.0);
  float b = radius(uL0) * sin(psi);
  float far = max(4.0 * abs(uL0), 50.0);
  float l = uL0, ph = 0.0, pl = cos(psi);
  outRay = vec4(ph, 0.0, 0.0, 0.0);
  for (int i = 0; i < 420; i++) {
    float r = radius(l);
    if (abs(l) > far && pl * sign(l) > 0.0) {
      outRay = vec4(ph + atan(b / r, abs(pl)), sign(l), 0.0, 0.0);
      return;
    }
    float h = 0.012 + 0.12 * max(0.0, abs(l) - uA);
    vec3 k1 = deriv(l, pl, b);
    vec3 k2 = deriv(l + 0.5 * h * k1.x, pl + 0.5 * h * k1.z, b);
    vec3 k3 = deriv(l + 0.5 * h * k2.x, pl + 0.5 * h * k2.z, b);
    vec3 k4 = deriv(l + h * k3.x, pl + h * k3.z, b);
    vec3 d = (h / 6.0) * (k1 + 2.0 * k2 + 2.0 * k3 + k4);
    l += d.x; ph += d.y; pl += d.z;
  }
}`;

const FS_WORM_VIEW = `#version 300 es
precision highp float;
in vec2 v_uv;
out vec4 fragColor;
uniform sampler2D u_rayTex;
uniform sampler2D u_worldTex;
uniform sampler2D u_heroBgTex;
uniform float u_n;
uniform vec2 u_tan;
uniform float u_pix;
uniform float u_l0;
uniform float u_plateMix;
uniform float u_viewAspect;
uniform float u_bgAspect;
uniform float u_time;

const float PI = 3.14159265;

vec2 coverUVWorm(vec2 scrUV, float viewAspect, float imgAspect) {
  vec2 uv = scrUV;
  if (viewAspect > imgAspect) {
    float sc = imgAspect / viewAspect;
    uv.y = uv.y * sc;
  } else {
    float sc = viewAspect / imgAspect;
    uv.x = (uv.x - 0.5) * sc + 0.5;
    uv.y = clamp(uv.y * 0.92 + 0.08, 0.0, 1.0);
  }
  return vec2(clamp(uv.x, 0.002, 0.998), clamp(1.0 - uv.y, 0.002, 0.998));
}

float wHash31(vec3 p) {
  p = fract(p * vec3(443.897, 441.423, 437.195));
  p += dot(p, p.yzx + 19.19);
  return fract((p.x + p.y) * p.z);
}
vec3 wHash33(vec3 p) {
  p = fract(p * vec3(443.897, 441.423, 437.195));
  p += dot(p, p.yxz + 19.19);
  return fract((p.xxy + p.yxx) * p.zyx);
}
float wNoise3(vec3 p) {
  vec3 i = floor(p), f = fract(p);
  f = f * f * (3.0 - 2.0 * f);
  return mix(
    mix(mix(wHash31(i), wHash31(i + vec3(1,0,0)), f.x),
        mix(wHash31(i + vec3(0,1,0)), wHash31(i + vec3(1,1,0)), f.x), f.y),
    mix(mix(wHash31(i + vec3(0,0,1)), wHash31(i + vec3(1,0,1)), f.x),
        mix(wHash31(i + vec3(0,1,1)), wHash31(i + vec3(1,1,1)), f.x), f.y),
    f.z
  );
}
float wFbm3(vec3 p) {
  float v = 0.0, a = 0.5;
  for (int i = 0; i < 4; i++) {
    v += a * wNoise3(p);
    p = p * 2.03 + vec3(13.7, 7.3, 19.1);
    a *= 0.5;
  }
  return v;
}

// Isotropic 3D cube-projected starfield layer (naturally stretches into Einstein arcs under gravitational lensing!)
vec3 starLayer(vec3 d, float scale, float density, float mu) {
  vec3 ad = abs(d);
  float m = max(ad.x, max(ad.y, ad.z));
  vec2 uv;
  float face;
  if (ad.x >= ad.y && ad.x >= ad.z) {
    uv = d.yz / m;
    face = d.x > 0.0 ? 1.0 : 2.0;
  } else if (ad.y >= ad.z) {
    uv = d.xz / m;
    face = d.y > 0.0 ? 3.0 : 4.0;
  } else {
    uv = d.xy / m;
    face = d.z > 0.0 ? 5.0 : 6.0;
  }
  vec2 g = uv * scale;
  vec2 id = floor(g);
  vec2 lv = fract(g) - 0.5;
  vec3 col = vec3(0.0);
  for (int oy = -1; oy <= 1; oy++) {
    for (int ox = -1; ox <= 1; ox++) {
      vec2 nid = id + vec2(float(ox), float(oy));
      vec3 rnd = wHash33(vec3(nid, face * 17.3 + scale * 0.13));
      if (rnd.x > density) continue;
      vec2 pos = (rnd.yz - 0.5) * 0.72;
      float dist = length(lv - vec2(float(ox), float(oy)) - pos);
      float rad = mix(0.038, 0.095, pow(rnd.x / density, 2.2));
      float core = exp(-pow(dist / rad, 2.0));
      float mag = mix(0.28, 1.0, pow(1.0 - rnd.x / density, 3.0));
      vec3 tint = mix(vec3(0.84, 0.88, 0.96), vec3(0.98, 0.96, 0.92), rnd.y);
      col += tint * core * mag;
    }
  }
  float gain = min(1.0 + 0.35 * max(0.0, mu - 1.0), 4.2);
  return col * gain;
}

vec3 sampleDeepSpace(vec3 d, float mu) {
  vec3 col = vec3(0.018, 0.019, 0.023);
  float band = exp(-pow((d.z * 0.78 + d.y * 0.36 + 0.08) / 0.34, 2.0));
  float dust1 = wFbm3(d * 3.0 + vec3(1.2, -0.7, 0.4));
  float dust2 = wFbm3(d * 6.4 - vec3(0.5, 2.1, 1.3));
  float neb = band * smoothstep(0.30, 0.82, dust1) * (0.55 + 0.45 * dust2);
  float nebGain = min(1.0 + 0.12 * max(0.0, mu - 1.0), 2.2);
  col += vec3(0.11, 0.115, 0.13) * neb * nebGain;
  col += starLayer(d, 42.0, 0.14, mu) * 0.95;
  col += starLayer(d, 96.0, 0.09, mu) * 0.62;
  // Ultra-restrained hairline silver-white lensing refraction sheen right along the wormhole sphere's critical edge
  float rimSheen = smoothstep(4.5, 28.0, mu) * 0.14;
  col += vec3(0.78, 0.81, 0.88) * rimSheen;
  return col;
}

// Serene luminous atmospheric mist orb while hero basalt plate is still loading (ZERO dark blob!)
vec3 sampleWaitMistOrb(vec3 d) {
  float el = asin(clamp(d.z, -1.0, 1.0));
  float az = atan(d.y, d.x);
  vec3 azDir = vec3(cos(az), sin(az), 0.0);
  float c1 = wFbm3(d * 2.4 + vec3(0.0, u_time * 0.045, 0.3));
  float c2 = wFbm3(d * 5.2 - vec3(u_time * 0.03, 1.2, 0.7));
  float mist = smoothstep(0.28, 0.82, 0.65 * c1 + 0.35 * c2);
  // Warm-white to silver-grey flowing overcast clouds (rgb 218..238)
  vec3 col = mix(vec3(0.855, 0.855, 0.848), vec3(0.935, 0.932, 0.918), mist);
  // Subtle distant veiled ridge shadow (rgb 162..192) so the sphere has atmospheric horizon depth without any black block
  float veilH = -0.18 + 0.07 * wFbm3(azDir * 2.2 + vec3(2.1, 1.3, 0.6));
  float veilMask = (1.0 - smoothstep(veilH - 0.16, veilH + 0.08, el)) * (0.45 + 0.55 * c1);
  vec3 veilCol = mix(vec3(0.64, 0.65, 0.67), vec3(0.76, 0.765, 0.77), smoothstep(-0.65, veilH, el));
  return mix(col, veilCol, veilMask * 0.52);
}

// 360-degree seamless C0 mirror-wrapped sampling of the real 2688x1512 basalt plate (u_heroBgTex)
// Exact 0.000 px continuity at +-halfFovX with forward frustum u_worldTex (which holds the single obsidian ring!)
vec3 sampleRealBasalt360(vec3 d) {
  float halfFovX = atan(u_tan.x);
  float az = atan(d.y, d.x);
  float el = asin(clamp(d.z, -1.0, 1.0));
  float uPin = (d.x > 1e-4) ? (0.5 + 0.5 * (d.y / (d.x * u_tan.x))) : 0.5;
  float vPin = (d.x > 1e-4) ? (0.5 + 0.5 * (d.z / (d.x * u_tan.y))) : 0.5;

  float uUnwrapped = (az > halfFovX)
    ? (1.0 + (az - halfFovX) / (2.0 * halfFovX))
    : (az < -halfFovX)
      ? ((az + halfFovX) / (2.0 * halfFovX))
      : uPin;
  float uTile = 1.0 - abs(mod(abs(uUnwrapped), 2.0) - 1.0);

  float cosAzClamp = cos(min(abs(az), halfFovX));
  float vSurf = 0.5 + 0.5 * (tan(clamp(el, -1.32, 1.32)) / max(cosAzClamp * u_tan.y, 1e-4));

  // Single branchless textureLod sample eliminates GPU 2x2 quad mipmap-derivative seams
  float vSample = clamp(vSurf, 0.002, 0.992);
  vec2 bgUv = coverUVWorm(vec2(uTile, vSample), u_viewAspect, u_bgAspect);
  vec3 panoCol = textureLod(u_heroBgTex, bgUv, 0.0).rgb;

  // Forward frustum weight (single obsidian ring + foreground cliff occlusion)
  float inWorld = 0.0;
  if (d.x > 0.02 && abs(az) <= halfFovX * 1.02) {
    inWorld = smoothstep(0.0, 0.06, uPin) * smoothstep(1.0, 0.94, uPin)
            * smoothstep(0.0, 0.06, vPin) * smoothstep(1.0, 0.94, vPin)
            * smoothstep(0.02, 0.10, d.x);
  }

  // Smooth out outer-frustum sky vignette ribs above the mountain horizon (vSurf > 0.32)
  // Average left/right edge sky (u=0.04 & u=0.96) so brightness matches u_worldTex edges 1:1 with zero box outline!
  if (vSurf > 0.32) {
    float vSky = clamp(vSurf, 0.32, 0.98);
    vec3 skyL = textureLod(u_heroBgTex, coverUVWorm(vec2(0.04, vSky), u_viewAspect, u_bgAspect), 3.0).rgb;
    vec3 skyR = textureLod(u_heroBgTex, coverUVWorm(vec2(0.96, vSky), u_viewAspect, u_bgAspect), 3.0).rgb;
    vec3 overcastSky = 0.5 * (skyL + skyR);
    float skySmooth = smoothstep(0.32, 0.62, vSurf) * (1.0 - inWorld * smoothstep(1.02, 0.92, vSurf));
    panoCol = mix(panoCol, overcastSky, skySmooth);
  }

  // Blend welded u_worldTex inside forward frustum BEFORE ground-plane feather so bottom edge melts seamlessly
  if (inWorld > 0.001) {
    vec3 wCol = textureLod(u_worldTex, clamp(vec2(uPin, vPin), vec2(0.002), vec2(0.998)), 0.0).rgb;
    panoCol = mix(panoCol, wCol, inWorld);
  }

  // True 3D perspective horizontal volcanic basalt ground plane for downward rays (vSurf < 0.11)
  // Reaches floorMix=1.0 strictly at vSurf=0.002 so ZERO clamped bottom row pixels are ever visible!
  if (vSurf < 0.11) {
    vec2 gp = vec2(d.y, d.x) / max(-d.z, 0.14);
    float rLarge = wFbm3(vec3(gp * 1.35, 0.4));
    float rMed = wFbm3(vec3(gp * 4.8, 1.7));
    float rFine = wNoise3(vec3(gp * 17.5, 3.1));
    float rockVal = clamp(0.45 * rLarge + 0.38 * rMed + 0.17 * rFine, 0.0, 1.0);
    float glint = smoothstep(0.68, 0.92, rMed * 0.6 + rFine * 0.4) * 0.045;
    vec3 basaltGround = mix(vec3(0.092, 0.095, 0.102), vec3(0.168, 0.172, 0.178), rockVal) + vec3(glint);
    float nadirFade = smoothstep(-0.35, -0.96, d.z);
    basaltGround = mix(basaltGround, mix(vec3(0.055, 0.057, 0.062), vec3(0.086, 0.089, 0.095), rockVal), nadirFade);
    float floorTop = mix(0.11, 0.004, smoothstep(2.0, 10.0, u_l0));
    float floorMix = smoothstep(floorTop, 0.002, vSurf);
    panoCol = mix(panoCol, basaltGround, floorMix);
  }
  return panoCol;
}

void main() {
  vec2 ndc = 2.0 * v_uv - 1.0;
  vec3 n = normalize(vec3(1.0, ndc.x * u_tan.x, ndc.y * u_tan.y));
  float psi = acos(clamp(n.x, -1.0, 1.0));
  vec3 tPerp = n - n.x * vec3(1.0, 0.0, 0.0);
  float tLen = length(tPerp);
  vec3 t = (tLen > 1e-6) ? (tPerp / tLen) : vec3(0.0, 1.0, 0.0);

  float fi = clamp(psi / PI * (u_n - 1.0), 0.0, u_n - 1.0001);
  int i0 = int(floor(fi));
  int i1 = min(i0 + 1, int(u_n) - 1);
  float fr = fi - float(i0);
  vec2 r0 = texelFetch(u_rayTex, ivec2(i0, 0), 0).rg;
  vec2 r1 = texelFetch(u_rayTex, ivec2(i1, 0), 0).rg;
  vec2 ray = (abs(r0.y - r1.y) < 0.5) ? mix(r0, r1, fr) : (fr < 0.5 ? r0 : r1);

  vec3 d = cos(ray.x) * vec3(1.0, 0.0, 0.0) + sin(ray.x) * t;
  vec3 Jx = dFdx(d);
  vec3 Jy = dFdy(d);
  float mu = min((u_pix * u_pix) / max(length(cross(Jx, Jy)), 1e-20), 50.0);

  vec3 col;
  if (ray.y < -0.5) {
    col = sampleDeepSpace(d, mu);
  } else if (ray.y > 0.5) {
    if (u_plateMix <= 0.001) {
      col = sampleWaitMistOrb(d);
    } else if (u_plateMix >= 0.999) {
      col = sampleRealBasalt360(d);
    } else {
      col = mix(sampleWaitMistOrb(d), sampleRealBasalt360(d), u_plateMix);
    }
    if (u_l0 > 14.0 && u_plateMix > 0.5) {
      float handoff = smoothstep(14.0, 22.0, u_l0);
      vec3 exactWorld = texelFetch(u_worldTex, ivec2(gl_FragCoord.xy), 0).rgb;
      col = mix(col, exactWorld, handoff);
    }
  } else {
    // Throat-trapped critical photon orbit: hairline dark gravity edge
    col = vec3(0.015, 0.016, 0.020);
  }

  fragColor = vec4(clamp(col, 0.0, 1.0), 1.0);
}`;

function smoothstep01(e0, e1, x) {
  const k = Math.max(0, Math.min(1, (x - e0) / (e1 - e0)));
  return k * k * (3 - 2 * k);
}

function halton(index, base) {
  let f = 1.0, r = 0.0, i = index;
  while (i > 0) { f /= base; r += f * (i % base); i = Math.floor(i / base); }
  return r;
}
function springStep(cur, vel, target, omega, dt) {
  const x = cur - target;
  const exp = Math.exp(-omega * dt);
  const nextX = (x + (vel + omega * x) * dt) * exp;
  const nextV = (vel - (vel + omega * x) * omega * dt) * exp;
  if (Math.abs(nextX) < 1e-5 && Math.abs(nextV) < 1e-4) return [target, 0];
  return [target + nextX, nextV];
}

function buildRotPair(yaw, pitch, spin = 0) {
  const apply = (x, y, z) => {
    let c = Math.cos(pitch), s = Math.sin(pitch);
    let ny = c * y + s * z, nz = -s * y + c * z;
    y = ny; z = nz;
    c = Math.cos(0.192 + yaw); s = Math.sin(0.192 + yaw);
    let nx = c * x + s * z; nz = -s * x + c * z;
    let lx = nx, ly = nz, lz = -y;
    if (spin) {
      const cs = Math.cos(spin), ss = Math.sin(spin);
      const rx = cs * lx + ss * lz, rz = -ss * lx + cs * lz;
      lx = rx; lz = rz;
    }
    return [lx, ly, lz];
  };
  const c0 = apply(1, 0, 0);
  const c1 = apply(0, 1, 0);
  const c2 = apply(0, 0, 1);
  const rot = new Float32Array([c0[0], c0[1], c0[2], c1[0], c1[1], c1[2], c2[0], c2[1], c2[2]]);
  const inv = new Float32Array([c0[0], c1[0], c2[0], c0[1], c1[1], c2[1], c0[2], c1[2], c2[2]]);
  return { rot, inv };
}

function computeSculptureRect(invRot, zoom, shiftX, shiftY, tw, th) {
  const roY = 0.22, roZ = 8.45;
  const tgtY = -0.07;
  let wwy = tgtY - roY, wwz = -roZ;
  const wwl = Math.hypot(wwy, wwz);
  wwy /= wwl; wwz /= wwl;
  const vvy = -wwz, vvz = wwy;

  const hx = 1.16, hy = 0.28, hz = 1.16, rG = 0.76;
  const minDim = Math.min(tw, th);
  let minX = tw, minY = th, maxX = 0, maxY = 0;
  const proj = (wx, wy, wz) => {
    const dy = wy - roY, dz = wz - roZ;
    const z = Math.max(0.5, dy * wwy + dz * wwz);
    const px = (wx * 2.62) / z;
    const py = ((dy * vvy + dz * vvz) * 2.62) / z;
    const fx = (px * zoom + shiftX) * minDim + 0.5 * tw;
    const fy = (py * zoom + shiftY) * minDim + 0.5 * th;
    if (fx < minX) minX = fx;
    if (fx > maxX) maxX = fx;
    if (fy < minY) minY = fy;
    if (fy > maxY) maxY = fy;
  };
  for (let sx = -1; sx <= 1; sx += 2) {
    for (let sy = -1; sy <= 1; sy += 2) {
      for (let sz = -1; sz <= 1; sz += 2) {
        const lx = sx * hx, ly = sy * hy, lz = sz * hz;
        proj(
          invRot[0] * lx + invRot[3] * ly + invRot[6] * lz,
          invRot[1] * lx + invRot[4] * ly + invRot[7] * lz,
          invRot[2] * lx + invRot[5] * ly + invRot[8] * lz
        );
      }
    }
  }
  proj( rG, 0, 0); proj(-rG, 0, 0);
  proj(0,  rG, 0); proj(0, -rG, 0);
  proj(0, 0,  rG); proj(0, 0, -rG);

  const pad = 12;
  const x0 = Math.max(0, Math.min(tw, Math.floor(minX - pad)));
  const y0 = Math.max(0, Math.min(th, Math.floor(minY - pad)));
  const x1 = Math.max(x0, Math.min(tw, Math.ceil(maxX + pad)));
  const y1 = Math.max(y0, Math.min(th, Math.ceil(maxY + pad)));
  return [x0, y0, x1, y1];
}

async function loadPionWasm(wasmUrl) {
  if (typeof document !== 'undefined' && document.documentElement.dataset.hasWasm === '0') return null;
  if (!wasmUrl) return null;
  const wasmAbs = new URL(wasmUrl, import.meta.url);
  const rtUrl = new URL(`./pion_wasm_rt_web.mjs${wasmAbs.search}`, wasmAbs).href;
  const rtPromise = import(rtUrl);
  rtPromise.catch(() => {});
  const resp = await fetch(wasmUrl);
  if (resp.status === 404) return null;
  if (!resp.ok) throw new Error(`Failed to fetch ${wasmUrl}: HTTP ${resp.status}`);
  const [{ createPionRuntime }, bytes] = await Promise.all([rtPromise, resp.arrayBuffer()]);
  const rt = createPionRuntime();
  const { instance } = await WebAssembly.instantiate(bytes, rt.imports);
  rt.bindExports(instance.exports);
  if (typeof instance.exports.main === 'function') instance.exports.main(0, 0n);
  instance.exports.brand_init();
  return { exports: instance.exports, sizeKB: (bytes.byteLength / 1024).toFixed(1) };
}

export async function mountHeroSculpture({
  canvas,
  wasmUrl = './assets/brand_rt.wasm',
  heroBgUrl = './assets/bg-hero-basalt-light.webp',
  heroDepthUrl = './assets/bg-hero-basalt-depth.webp',
  onReady = null,
  onPortalOpen = null,
  // Where the page opened: a void progress already scrolled to (0 = top of the hero) and whether to
  // skip the daylight wormhole entry (the page opened below the top, e.g. a reload or a #section link).
  initialVoid = 0,
  skipWarp = false,
}) {
  const BOOT_T0 = performance.now();
  const gl = canvas.getContext('webgl2', {
    antialias: false,
    alpha: false,
    depth: false,
    stencil: false,
    preserveDrawingBuffer: false,
    powerPreference: 'high-performance',
  });
  if (!gl) {
    const sticky = canvas.closest && canvas.closest('.hero-sticky');
    if (sticky) sticky.classList.add('has-bg-fallback');
    if (onReady) onReady({ webgl: false });
    if (onPortalOpen) onPortalOpen({ webgl: false });
    const rm = !!(window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
    return {
      setVoidTarget() {}, setPaused() {}, stepDeterministic() {}, replayWarp() {}, settleWarp() {},
      getStats() { return { webgl: false, rafActive: false, reducedMotion: rm, portalOpen: 1 }; },
    };
  }

  const dbgExt = gl.getExtension('WEBGL_debug_renderer_info');
  const rendererName = dbgExt ? gl.getParameter(dbgExt.UNMASKED_RENDERER_WEBGL) : gl.getParameter(gl.RENDERER);
  const isSoftwareGL = /swiftshader|llvmpipe|software/i.test(rendererName || '');
  const hasFloat = !!gl.getExtension('EXT_color_buffer_float');
  const khrParallel = gl.getExtension('KHR_parallel_shader_compile');
  let W = null;
  const wasmLoad = loadPionWasm(wasmUrl).catch(() => null);
  wasmLoad.then((wasmMod) => {
    if (!wasmMod) return;
    W = wasmMod.exports;
    // Start the Wasm spring where the page is, not at the top.
    if (W.brand_snap_scroll) W.brand_snap_scroll(voidCur);
  });

  const startProg = (vsSrc, fsSrc) => {
    const vs = gl.createShader(gl.VERTEX_SHADER); gl.shaderSource(vs, vsSrc); gl.compileShader(vs);
    const fs = gl.createShader(gl.FRAGMENT_SHADER); gl.shaderSource(fs, fsSrc); gl.compileShader(fs);
    const prog = gl.createProgram(); gl.attachShader(prog, vs); gl.attachShader(prog, fs); gl.linkProgram(prog);
    return { prog, vs, fs };
  };
  const finishProg = ({ prog, vs, fs }) => {
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      throw new Error(gl.getProgramInfoLog(prog) || gl.getShaderInfoLog(fs) || gl.getShaderInfoLog(vs));
    }
    gl.deleteShader(vs); gl.deleteShader(fs);
    return prog;
  };

  const reducedMotionMQ = window.matchMedia ? window.matchMedia('(prefers-reduced-motion: reduce)') : null;
  let reducedMotion = !!(reducedMotionMQ && reducedMotionMQ.matches);
  const noWarpParam = typeof location !== 'undefined' && location.search.indexOf('no-warp') >= 0;
  let wantsWormhole = !reducedMotion && !noWarpParam && hasFloat && !isSoftwareGL;

  // Two-stage async shader compilation:
  // Stage 1 (wormhole path): compile & link only the 2 lightweight wormhole shaders so frame 1 paints 3D starfield immediately.
  // Stage 2: kick off the 5 heavy raymarching shaders in parallel after frame 1 paints, overlapping GPU compile with image download.
  let progWormRays = null;
  let progWormView = null;
  if (wantsWormhole) {
    try {
      const pWormRays = startProg(VS_FULL, FS_WORM_RAYS);
      const pWormView = startProg(VS_FULL, FS_WORM_VIEW);
      progWormRays = finishProg(pWormRays);
      progWormView = finishProg(pWormView);
    } catch {
      progWormRays = null;
      progWormView = null;
      wantsWormhole = false;
    }
  }
  const vao = gl.createVertexArray();
  gl.bindVertexArray(vao);

  const getLocs = (prog, names) => {
    const o = {};
    for (const n of names) o[n] = gl.getUniformLocation(prog, n);
    return o;
  };
  const wrL = progWormRays ? getLocs(progWormRays, ['uL0', 'uRho', 'uA', 'uM', 'uN']) : null;
  const wvL = progWormView ? getLocs(progWormView, [
    'u_rayTex', 'u_worldTex', 'u_heroBgTex', 'u_n', 'u_tan', 'u_pix', 'u_l0',
    'u_plateMix', 'u_viewAspect', 'u_bgAspect', 'u_time',
  ]) : null;

  let pendingMain = null;
  let progEnv = null, progBg = null, progSculp = null, progTaau = null, progRcas = null;
  let envL = null, bgL = null, scL = null, tL = null, rL = null;
  let contextFailed = false;
  let portalNotified = false;
  let rafId = 0;
  let cliffTex = null;
  let releaseWormholeTargets = () => {};
  const stopLoop = () => {
    if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
  };
  const fallbackToStatic = () => {
    if (contextFailed) return;
    contextFailed = true;
    stopLoop();
    try { releaseWormholeTargets(); } catch {}
    if (cliffTex) { try { gl.deleteTexture(cliffTex); } catch {} cliffTex = null; }
    canvas.classList.remove('is-live');
    const sticky = (canvas.closest && canvas.closest('.hero-sticky')) || document.getElementById('hero-sticky');
    if (sticky) sticky.classList.add('has-bg-fallback');
    if (!portalNotified) {
      portalNotified = true;
      if (onPortalOpen) onPortalOpen({ webgl: false, reducedMotion });
    }
  };
  canvas.addEventListener('webglcontextlost', (e) => {
    e.preventDefault();
    fallbackToStatic();
  });

  const kickMainProgs = () => {
    if (contextFailed || pendingMain || progEnv) return;
    if (gl.isContextLost()) { fallbackToStatic(); return; }
    try {
      pendingMain = {
        pEnv: startProg(VS_FULL, FS_ENV),
        pBg: startProg(VS_FULL, FS_BG),
        pSculp: startProg(VS_RECT, FS_SCULP_PION),
        pTaau: startProg(VS_FULL, FS_TAAU),
        pRcas: startProg(VS_FULL, FS_RCAS),
      };
    } catch {
      pendingMain = null;
      fallbackToStatic();
    }
  };
  const mainProgsCompiled = () => {
    if (progEnv) return true;
    if (!pendingMain) return false;
    if (!khrParallel) return true;
    const status = khrParallel.COMPLETION_STATUS_KHR;
    return !!(
      gl.getProgramParameter(pendingMain.pEnv.prog, status) &&
      gl.getProgramParameter(pendingMain.pBg.prog, status) &&
      gl.getProgramParameter(pendingMain.pSculp.prog, status) &&
      gl.getProgramParameter(pendingMain.pTaau.prog, status) &&
      gl.getProgramParameter(pendingMain.pRcas.prog, status)
    );
  };
  const ensureMainProgs = () => {
    if (contextFailed || gl.isContextLost()) { fallbackToStatic(); return false; }
    if (progEnv) return true;
    if (!pendingMain) kickMainProgs();
    if (!pendingMain) return false;
    try {
      progEnv = finishProg(pendingMain.pEnv);
      progBg = finishProg(pendingMain.pBg);
      progSculp = finishProg(pendingMain.pSculp);
      progTaau = finishProg(pendingMain.pTaau);
      progRcas = finishProg(pendingMain.pRcas);
      pendingMain = null;
      envL = getLocs(progEnv, ['u_dayMix', 'u_light', 'u_envHdr', 'u_slitMix']);
      bgL = getLocs(progBg, [
        'u_heroBgTex', 'u_bgDepthTex', 'u_heroBgReady', 'u_heroBgAspect',
        'u_res', 'u_offset', 'u_zoom', 'u_j0', 'u_dayMix', 'u_light', 'u_slitMix',
        'u_dotScale', 'u_dotDrift', 'u_time', 'u_voidOpen', 'u_groundY', 'u_isNarrow',
      ]);
      scL = getLocs(progSculp, [
        'u_rect', 'u_envTex', 'u_envHdr', 'u_res', 'u_offset', 'u_zoom',
        'u_prevShift', 'u_prevZoom', 'u_rotMat', 'u_invRotMat', 'u_prevInvRotMat',
        'u_twistCS', 'u_j0', 'u_zero', 'u_dayMix', 'u_light', 'u_slitMix',
      ]);
      tL = getLocs(progTaau, [
        'u_bgTex', 'u_sculpTex', 'u_motionTex', 'u_histTex', 'u_traceRes', 'u_capRes', 'u_outRes',
        'u_sculpRectUV', 'u_j0', 'u_reset', 'u_moving',
      ]);
      rL = getLocs(progRcas, [
        'u_tex', 'u_heroBgTex', 'u_bgDepthTex', 'u_sculpTex', 'u_cliffTex', 'u_heroBgReady', 'u_heroBgAspect',
        'u_res', 'u_sculpScale', 'u_sculpRectUV', 'u_sharp',
        'u_dayMix', 'u_voidOpen', 'u_time', 'u_bhCenterUV', 'u_light', 'u_swFast', 'u_groundY', 'u_isNarrow',
      ]);
      return true;
    } catch {
      pendingMain = null;
      fallbackToStatic();
      return false;
    }
  };
  if (!wantsWormhole) {
    if (!ensureMainProgs()) {
      return {
        setVoidTarget() {}, setPaused() {}, stepDeterministic() {}, replayWarp() {}, settleWarp() {},
        waitPlates: () => Promise.resolve(),
        getStats() { return { webgl: false, rafActive: false, reducedMotion, portalOpen: 1 }; },
      };
    }
  }

  // Upload bg-hero-basalt-light.webp & bg-hero-basalt-depth.webp to GPU textures
  const makePlaceholderTex = (rgba) => {
    const tex = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array(rgba));
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    return tex;
  };
  const heroBgTex = makePlaceholderTex([242, 241, 237, 255]);
  const bgDepthTex = makePlaceholderTex([0, 0, 0, 255]);

  // 1344-column 16-bit geometric basalt cliff heightfield y_cliff(x) packed as RG8 NEAREST texture
  const CLIFF_HEIGHT_B64 = 'ksQAAQ0nGwAcKA4CAAAAAAAAAAENJxsDAxs1NRsFDSlHdT8dJQ0LITtptwHjAXkOjAGoAT4MAAUHAQMFDR8pFwcAAQACBgQGAAMJBwUDAAICCgwUIBALAAQziwFnFwEAAiZARV8dIRsPFxsVGy0pHRkZGSUhFxMJDOAB/gS8A0YAAAtTe2nDAY8BJ8sByQSXA0EBAQMDAQEAAQEFBQEeUjgvpQF3GQAIGh4OAgAGCAoEAQkHAhQoFAIHBwUDAQMDBRMRDwtE4APEBswE2gEcAAAAAAAAAAAAAAAAAAAAAAAACHC+At4BRt4BvgJuCAAAAAAAAAAAAAAAAAAAAEKuA/4E7AFWvAP+BN4BLtABvgJ8DAAAAAAAAAAe0AHAAnwmuAG0ApYBNtIBvgJ+CCvpAbECW0B2OAYAFooByAFGBAAg0AG+Anwq0AHAAnwq0AHAAnwKAAAAHLgBsgKYARYCAAAAAAAANMwC4AOmAQQnVVFZRSsNAQAAAAAAAAAEHCgOAgAAAAQcKA4EHCgOAAAAAAANNUMfAwAAAAQcKA4AAAAAAA0nGwMBDScbAwAAAAAAAA0nGwMAAA0pLUdDEQAAAAAAAAIcdpYBCEkoA2knDAQXSW9pNw0fV19zjQG1AbEBTzlnYSsTHx0UMhQAAAUPCwcADjB0ggE8IiomPjASAwsUaFQOCBAeFA9DQxEAAAAAAA4qKjI2OjYaHWNDAR4UB0tlPLgClAJEDB4FN0lXPw8eAm+dASsQcpQCwgEkCAZTuQEgJ/8BbQYQHlqkAQKhAU0PDRthqwGfAXcxESE5RyUDCjJiPggLER8nDQAAAAENJxkFAAANJx8lT2FLR0M7O0c1DQEAAAADHSkpNTUdAQ4oGgE1a0cRAAAAAyNpM0QwJTNdSR8fQ4EBiwFrMxMbPTUvlQHdAXMZAwQQFCB+zgFyHAwMGl6KAVYsHBxGUDYyNlR4TBwOEiAoHBIMCAYgjAGiASuPAS0ICRMDBScNKhQtJycxEQMACgAbMU+PAZ0BbyFuzALmARYvPUFbbV8vExkRAChsngHyAcYCwAKoASgIBxUhEQQsUE5GLigUBgYUGBYSGB4mLDhIBAEeEBhuogFYKBxY1gGUATImDgAEHCwwUl4wYPoBxAE4DCRgXhwCAAMbJwsQSGRWNhABJ3+JAVcEtAGIAnAqIBIEAAAAAAISIBYEAAIYVKIBkAFEIAwCAA44UEggBg4oHAAbJw0CDBYUIlSEArYDlgJgLBoaEBGPAcsCqwJBsAH6AZQBZuIBugKOAQ5LmQLnATsFAQAAByEtXXcpAQAAAxsnDQAAAAAQRGo8ABcbDRGHAU12Z6sCswLPAu0BfY0BnQGPAdcB/wKTA+8BW0VRVzsjP11BCzpeQBgNgwHrAb8BpwGbAX2NAdMBxwFNESl1cyUGHCIiPkAgBgEnOQVwxgGSAb4BgAE4GhnDAZsCaQQ8NjrCAYICbk5YLhosGgQAAQMJI4cBnwLXAUELAhM9JQMBBxUbLzlJiwFbEwkBBAEFBx1fqQHlAekBWQkABAIGGDhCPiACAAAQOD4yFAMRDQQgUmguAg0JAhgoGAgODgAFBBAULiwUCAQBBBIkJgoFGRkVHWP9Ab8BKw0NKVE7LSUTBRKgAYwCeA4ACCQ0KgHFAf8CnQISMGE7CwQEChg8PhwiOjQWCAMDJO4B3gKUAQofUa8BgwFZvQElogKKAjwCAAABIV8W+AGSAb8B3wHMAVzZAo8CRXH/AfEBkQE5L1llRSEhIw8FG1ttTUGfAfcB9QHNAVMVIQsQEysjIRcdZfsB7wHNAckBZRECBgItnwHVAZkBQTGTAecBsQFdNxcBAgQEAQcXKT0xFx0jMXejAWEdFSUVBixcXDwkEggMKC4UBgomQko6NC4aEiAiDAIGFA0tCAVneT0XDxUXFxUbJzkvGR8xJRUbP08vRX97eVUpKyUhSYEBeVdHQ0E/PUFNW0UhFzVJQTMzLzlHPyEFDiIWCgoQFBQOChYwTF5qRBoOBwUCAgIMFAgFGy0fERkjJxs=';
  const decodeCliffRG8 = (b64, count) => {
    const bin = atob(b64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    const out = new Uint8Array(count * 2);
    let q = bytes[0] | (bytes[1] << 8);
    out[0] = (q >> 8) & 255;
    out[1] = q & 255;
    let pos = 2;
    for (let i = 1; i < count; i++) {
      let zz = 0, shift = 0;
      while (true) {
        const b = bytes[pos++];
        zz |= (b & 0x7f) << shift;
        if (!(b & 0x80)) break;
        shift += 7;
      }
      const d = (zz >>> 1) ^ -(zz & 1);
      q = Math.max(0, Math.min(65535, q + d));
      out[i * 2] = (q >> 8) & 255;
      out[i * 2 + 1] = q & 255;
    }
    return out;
  };
  cliffTex = gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D, cliffTex);
  gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RG8, 1344, 1, 0, gl.RG, gl.UNSIGNED_BYTE, decodeCliffRG8(CLIFF_HEIGHT_B64, 1344));
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  gl.pixelStorei(gl.UNPACK_ALIGNMENT, 4);

  let heroBgReady = 0.0;
  let heroBgAspect = 16 / 9;
  const loadTex = (url, tex, isColor) => new Promise((resolve) => {
    const im = new Image();
    im.decoding = 'async';
    im.onload = () => {
      gl.bindTexture(gl.TEXTURE_2D, tex);
      gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, im);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
      gl.generateMipmap(gl.TEXTURE_2D);
      if (isColor) heroBgAspect = im.naturalWidth / Math.max(1, im.naturalHeight);
      resolve(true);
    };
    im.onerror = () => resolve(false);
    im.src = url;
  });
  const imgPromise = Promise.all([
    loadTex(heroBgUrl, heroBgTex, true),
    loadTex(heroDepthUrl, bgDepthTex, false),
  ]).then(([okColor]) => {
    if (okColor) heroBgReady = 1.0;
    ctx.historyValid = false;
  });

  // Environment dome FBO
  let envHdr = hasFloat;
  const ENV_W = 128, ENV_H = 64;
  const envTex = gl.createTexture();
  const envFbo = gl.createFramebuffer();
  const allocEnv = (useFloat) => {
    gl.bindTexture(gl.TEXTURE_2D, envTex);
    gl.texImage2D(gl.TEXTURE_2D, 0, useFloat ? gl.RGBA16F : gl.RGBA8, ENV_W, ENV_H, 0, gl.RGBA, useFloat ? gl.HALF_FLOAT : gl.UNSIGNED_BYTE, null);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.bindFramebuffer(gl.FRAMEBUFFER, envFbo);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, envTex, 0);
    return gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE;
  };
  if (envHdr && !allocEnv(true)) { envHdr = false; allocEnv(false); }
  else if (!envHdr) allocEnv(false);
  gl.bindFramebuffer(gl.FRAMEBUFFER, null);

  const ctx = {
    outW: 0, outH: 0, capW: 0, capH: 0, prevTw: 0, prevTh: 0, dpr: 2,
    renderScale: 0.96,
    histTex: [null, null], histFbo: [null, null], histIdx: 0,
    bgTex: null, bgFbo: null, sculpTex: null, motionTex: null, sculpFbo: null,
    rayTex: null, rayFbo: null, worldTex: null, worldFbo: null, worldW: 0, worldH: 0,
    envKey: '', frameIdx: 0, historyValid: false, presented: false,
    prevInvRot: null, prevShift: [0, 0], prevZoom: 1.0, prevRect: null,
    frameTimesMs: [],
  };

  const makeTex = (w, h, internalFmt, fmt, type, filter) => {
    const t = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texImage2D(gl.TEXTURE_2D, 0, internalFmt, w, h, 0, fmt, type, null);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    return t;
  };

  const ensureTargets = () => {
    const rect = canvas.getBoundingClientRect();
    const cssW = Math.max(1, Math.round(rect.width || window.innerWidth));
    const cssH = Math.max(1, Math.round(rect.height || window.innerHeight));
    const rawDpr = window.devicePixelRatio || 1;
    const dpr = isSoftwareGL ? 1.0 : Math.min(Math.max(rawDpr, 1.5), 2.0, 2880 / cssW);
    if (isSoftwareGL) ctx.renderScale = 0.45;
    const outW = Math.max(1, Math.round(cssW * dpr));
    const outH = Math.max(1, Math.round(cssH * dpr));
    if (ctx.outW === outW && ctx.outH === outH && ctx.histTex[0]) return;

    canvas.width = outW; canvas.height = outH;
    ctx.outW = outW; ctx.outH = outH; ctx.dpr = dpr;
    ctx.capW = outW; ctx.capH = outH;
    ctx.prevTw = 0; ctx.prevTh = 0;
    ctx.historyValid = false; ctx.prevRect = null;

    for (let i = 0; i < 2; i++) {
      if (ctx.histTex[i]) gl.deleteTexture(ctx.histTex[i]);
      if (ctx.histFbo[i]) gl.deleteFramebuffer(ctx.histFbo[i]);
      const t = makeTex(outW, outH, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, gl.LINEAR);
      const fb = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, fb);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, t, 0);
      ctx.histTex[i] = t; ctx.histFbo[i] = fb;
    }
    for (const t of [ctx.bgTex, ctx.sculpTex, ctx.motionTex]) if (t) gl.deleteTexture(t);
    for (const fb of [ctx.bgFbo, ctx.sculpFbo]) if (fb) gl.deleteFramebuffer(fb);

    ctx.bgTex = makeTex(ctx.capW, ctx.capH, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, gl.LINEAR);
    ctx.bgFbo = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, ctx.bgFbo);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, ctx.bgTex, 0);

    ctx.sculpTex = makeTex(ctx.capW, ctx.capH, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, gl.NEAREST);
    ctx.motionTex = makeTex(ctx.capW, ctx.capH, hasFloat ? gl.RG16F : gl.RGBA8, hasFloat ? gl.RG : gl.RGBA, hasFloat ? gl.HALF_FLOAT : gl.UNSIGNED_BYTE, gl.NEAREST);
    ctx.sculpFbo = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, ctx.sculpFbo);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, ctx.sculpTex, 0);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT1, gl.TEXTURE_2D, ctx.motionTex, 0);
    gl.drawBuffers([gl.COLOR_ATTACHMENT0, gl.COLOR_ATTACHMENT1]);
    gl.disable(gl.SCISSOR_TEST);
    gl.clearBufferfv(gl.COLOR, 0, [0, 0, 0, 0]);
    gl.clearBufferfv(gl.COLOR, 1, [0, 0, 0, 0]);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
  };

  const WORM_N = 512;
  const WORM_RHO = 1.0;
  const WORM_A = 0.005;
  const WORM_M = 0.08 / 1.42953;
  const WORM_TAN_Y = Math.tan((25.0 * Math.PI) / 180.0);

  releaseWormholeTargets = () => {
    if (ctx.worldTex) { gl.deleteTexture(ctx.worldTex); ctx.worldTex = null; }
    if (ctx.worldFbo) { gl.deleteFramebuffer(ctx.worldFbo); ctx.worldFbo = null; }
    if (ctx.rayTex) { gl.deleteTexture(ctx.rayTex); ctx.rayTex = null; }
    if (ctx.rayFbo) { gl.deleteFramebuffer(ctx.rayFbo); ctx.rayFbo = null; }
    ctx.worldW = 0; ctx.worldH = 0;
  };
  const ensureWormholeTargets = () => {
    if (!progWormRays || !progWormView) return false;
    if (!ctx.rayTex) {
      ctx.rayTex = makeTex(WORM_N, 1, gl.RGBA32F, gl.RGBA, gl.FLOAT, gl.NEAREST);
      ctx.rayFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, ctx.rayFbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, ctx.rayTex, 0);
      if (gl.checkFramebufferStatus(gl.FRAMEBUFFER) !== gl.FRAMEBUFFER_COMPLETE) {
        releaseWormholeTargets();
        return false;
      }
    }
    if (!ctx.worldTex || ctx.worldW !== ctx.outW || ctx.worldH !== ctx.outH) {
      if (ctx.worldTex) gl.deleteTexture(ctx.worldTex);
      if (ctx.worldFbo) gl.deleteFramebuffer(ctx.worldFbo);
      ctx.worldTex = makeTex(ctx.outW, ctx.outH, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, gl.LINEAR);
      ctx.worldFbo = gl.createFramebuffer();
      gl.bindFramebuffer(gl.FRAMEBUFFER, ctx.worldFbo);
      gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, ctx.worldTex, 0);
      ctx.worldW = ctx.outW;
      ctx.worldH = ctx.outH;
    }
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    return true;
  };

  // Deep-space dot lattice: cell size and its slow drift, wrapped to one cell in double precision so a
  // page left open for days draws the same lattice as one opened a second ago.
  const DOT_SCALE = 1.0;
  const DOT_CELL = 0.21 * DOT_SCALE;
  const wrapCell = (x) => ((x % DOT_CELL) + DOT_CELL) % DOT_CELL;
  const dotDrift = (t) => [wrapCell(0.088 * t), wrapCell(-0.032 * t)];

  // Interactive & cinematic state
  let voidTarget = Math.max(0, Math.min(1, +initialVoid || 0)), voidCur = voidTarget, voidVel = 0;
  const REST_LIGHT = [0.08, -0.05];
  let lightTarget = [REST_LIGHT[0], REST_LIGHT[1]], lightCur = [REST_LIGHT[0], REST_LIGHT[1]], lightVel = [0, 0];
  let ambientT = 0;
  // Ambient clock of the floating sculpture: it only advances in deep space, so the grounded ring never drifts.
  let floatT = 0;
  let paused = false;
  let firstFrameMs = 0;
  let deterministicMode = false;
  const canWormhole = !skipWarp && wantsWormhole && !!progWormRays && !!progWormView;
  let wormholeActive = canWormhole;
  let wormFlightStarted = !canWormhole;
  let wormL0 = canWormhole ? -5.8 : 22.0;
  let wormFlightStartL0 = -5.8;
  let wormElapsed = canWormhole ? 0.0 : 1.35;
  let worldReadyMix = canWormhole ? 0.0 : 1.0;
  let lastWormL0 = 1e9;
  let platesReady = false;
  let platesReadyAt = 0;
  let dirtyFrames = reducedMotion ? 0 : 2;

  const hermite = (p0, p1, m0, m1, u) => {
    const u2 = u * u, u3 = u2 * u;
    return (2 * u3 - 3 * u2 + 1) * p0 + (u3 - 2 * u2 + u) * m0 + (-2 * u3 + 3 * u2) * p1 + (u3 - u2) * m1;
  };
  const evalWormL0 = (t, startL0) => {
    if (t <= 0.0) return startL0;
    if (t < 0.36) {
      const u = t / 0.36;
      return hermite(startL0, -0.85, 0.55 * 0.36, 6.8 * 0.36, u);
    }
    if (t < 0.70) {
      const u = (t - 0.36) / 0.34;
      return hermite(-0.85, 1.80, 6.8 * 0.34, 15.2 * 0.34, u);
    }
    if (t < 1.25) {
      const u = (t - 0.70) / 0.55;
      return hermite(1.80, 22.0, 15.2 * 0.55, 0.0, u);
    }
    return 22.0;
  };

  const isSettled = () => (
    !wormholeActive &&
    Math.abs(voidCur - voidTarget) < 1e-4 && Math.abs(voidVel) < 1e-4 &&
    Math.abs(lightCur[0] - lightTarget[0]) < 1e-4 && Math.abs(lightCur[1] - lightTarget[1]) < 1e-4
  );

  const renderStep = (dt) => {
    if (contextFailed || gl.isContextLost()) { fallbackToStatic(); return; }
    const tStart = performance.now();
    if (wormholeActive && !wormFlightStarted && platesReady) {
      if (mainProgsCompiled() || (tStart - platesReadyAt >= 1200)) {
        triggerPortalExit();
      }
    }
    if (reducedMotion) {
      if (wormholeActive) { wormholeActive = false; releaseWormholeTargets(); }
      wormFlightStarted = true;
      wormL0 = 22.0;
      wormElapsed = 2.0;
      worldReadyMix = 1.0;
      voidCur = voidTarget; voidVel = 0;
      lightCur[0] = lightTarget[0]; lightCur[1] = lightTarget[1];
      lightVel[0] = 0; lightVel[1] = 0;
      if (W) {
        W.brand_tick(dt, voidTarget, lightTarget[0], lightTarget[1], 1);
      }
    } else {
      ambientT += dt;
      if (wormholeActive) {
        if (!wormFlightStarted) {
          wormL0 = Math.min(-4.4, wormL0 + 0.55 * dt);
          worldReadyMix = 0.0;
        } else {
          wormElapsed = Math.min(1.35, wormElapsed + dt);
          worldReadyMix = heroBgReady > 0.5 ? Math.min(1.0, wormElapsed / 0.22) : 0.0;
          wormL0 = evalWormL0(wormElapsed, wormFlightStartL0);
        }
      }
      [voidCur, voidVel] = springStep(voidCur, voidVel, voidTarget, 7.5, dt);
      floatT += dt * smoothstep01(0.18, 0.88, voidCur);
      if (W) {
        W.brand_tick(dt, voidTarget, lightTarget[0], lightTarget[1], 0);
        lightCur[0] = W.brand_get(3);
        lightCur[1] = W.brand_get(5);
      } else {
        [lightCur[0], lightVel[0]] = springStep(lightCur[0], lightVel[0], lightTarget[0], 7.0, dt);
        [lightCur[1], lightVel[1]] = springStep(lightCur[1], lightVel[1], lightTarget[1], 7.0, dt);
      }
    }

    ensureTargets();

    const isNarrow = window.innerWidth <= 820;
    const viewAspect = ctx.outW / Math.max(1, ctx.outH);
    const valleyTexY = 0.165;
    const groundScreenY = viewAspect > heroBgAspect
      ? valleyTexY * (viewAspect / heroBgAspect)
      : (valleyTexY - 0.08) / 0.92;
    const baseOffX = isNarrow ? 0.0 : 0.31;
    const baseZoom = isNarrow ? 0.54 : 0.62;
    const ringScreenR = 0.335 * baseZoom;
    // Lock desktop ring base ~24% embedded into the mid-ground basalt valley floor across all widescreen aspect ratios
    const baseOffY = isNarrow ? 0.38 : ((groundScreenY + ringScreenR * 0.38) - 0.5) * 2.0;

    const offX = baseOffX;
    // Cinematic push-in: glides from grounded valley floor to centered deep-space poise (0.02)
    const offY = baseOffY * (1.0 - voidCur) + 0.02 * voidCur;
    // Ring and mountain stay 100% physically locked together during portal exit (ZERO separate zoom/spin!)
    const zoom = baseZoom + (isNarrow ? 0.14 : 0.50) * voidCur;

    // Grounded in the daylight valley (voidCur 0) the ring is part of the landscape: no ambient sway, no pointer
    // rotation or translation, no light sweep. floatSpace eases the floating, pointer-reactive sculpture back in
    // only as the scene rolls into deep space.
    const floatSpace = smoothstep01(0.18, 0.88, voidCur);
    const t = floatT;
    // Wrapped so easing back from a long deep-space visit turns the ring at most half a revolution.
    const ambSpinRaw = t * 0.11 + Math.sin(t * 0.19) * 0.03;
    const ambSpin = ambSpinRaw - 2.0 * Math.PI * Math.round(ambSpinRaw / (2.0 * Math.PI));
    const ambYaw = Math.sin(t * 0.17) * 0.11 + Math.sin(t * 0.26 + 1.4) * 0.04;
    const ambPitch = Math.sin(t * 0.13 + 0.6) * 0.055;

    // Every pass reads this one stage light, so the ring anchor (Pass 1 and Pass 2), the background parallax,
    // the environment dome and the sculpture shading all hold the resting light while grounded.
    const effLx = REST_LIGHT[0] + (lightCur[0] - REST_LIGHT[0]) * floatSpace;
    const effLy = REST_LIGHT[1] + (lightCur[1] - REST_LIGHT[1]) * floatSpace;
    const yaw = 0.04 + effLx * 0.22 + ambYaw * floatSpace;
    const pitch = 0.02 + effLy * 0.14 + ambPitch * floatSpace;
    const spin = (ambSpin + voidCur * 0.85) * floatSpace;

    // Day/dark lighting transitions smoothly in sync with the black-hole singularity expansion
    const dayMix = Math.max(0.0, Math.min(1.0, 1.0 - voidCur));
    const slitMix = Math.max(0.0, Math.min(1.0, voidCur));

    const tw = Math.max(1, Math.min(ctx.capW, Math.round(ctx.outW * ctx.renderScale)));
    const th = Math.max(1, Math.min(ctx.capH, Math.round(ctx.outH * ctx.renderScale)));
    const scaleChanged = (tw !== ctx.prevTw || th !== ctx.prevTh);
    ctx.prevTw = tw; ctx.prevTh = th;

    const { rot, inv } = buildRotPair(yaw, pitch, spin);
    const minDim = Math.min(tw, th);
    const anchorX = offX - effLx * 0.042;
    const anchorY = offY + effLy * 0.030;
    const shiftX = anchorX * (tw / minDim) * 0.5;
    const shiftY = anchorY * 0.5;
    ctx.ringPose = { anchorX, anchorY, yaw, pitch, spin, floatSpace };
    if (!ctx.prevInvRot) {
      ctx.prevInvRot = inv;
      ctx.prevShift = [shiftX, shiftY];
      ctx.prevZoom = zoom;
    }

    const jIdx = (ctx.frameIdx % 16) + 1;
    const jx = ctx.frameIdx === 0 ? 0.0 : (halton(jIdx, 2) - 0.5);
    const jy = ctx.frameIdx === 0 ? 0.0 : (halton(jIdx, 3) - 0.5);

    gl.bindVertexArray(vao);

    const useWormhole = wormholeActive && ensureWormholeTargets();
    const needWorldRender = !useWormhole || (heroBgReady > 0.5 && wormFlightStarted);
    if (needWorldRender) {
    if (!ensureMainProgs()) return;

    // Pass 0: Environment dome
    const q = (v) => Math.round(v * 80);
    const envKey = `${q(dayMix)}_${q(effLx)}_${q(effLy)}_${q(slitMix)}`;
    if (ctx.envKey !== envKey) {
      ctx.envKey = envKey;
      gl.disable(gl.SCISSOR_TEST);
      gl.bindVertexArray(vao);
      gl.bindFramebuffer(gl.FRAMEBUFFER, envFbo);
      gl.viewport(0, 0, ENV_W, ENV_H);
      gl.useProgram(progEnv);
      gl.uniform1f(envL.u_dayMix, dayMix);
      gl.uniform2f(envL.u_light, effLx, effLy);
      gl.uniform1f(envL.u_envHdr, envHdr ? 1.0 : 0.0);
      gl.uniform1f(envL.u_slitMix, slitMix);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      gl.bindTexture(gl.TEXTURE_2D, envTex);
      gl.generateMipmap(gl.TEXTURE_2D);
    }

    // Pass 1: Basalt horizon + 2.5D depth-aware lensing + SDF ring shadow + singularity void expansion
    gl.enable(gl.SCISSOR_TEST);
    gl.scissor(0, 0, tw, th);
    gl.bindFramebuffer(gl.FRAMEBUFFER, ctx.bgFbo);
    gl.viewport(0, 0, tw, th);
    gl.useProgram(progBg);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, heroBgTex);
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, bgDepthTex);
    gl.uniform1i(bgL.u_heroBgTex, 0);
    gl.uniform1i(bgL.u_bgDepthTex, 1);
    gl.uniform1f(bgL.u_heroBgReady, heroBgReady);
    gl.uniform1f(bgL.u_heroBgAspect, heroBgAspect);
    gl.uniform2f(bgL.u_res, tw, th);
    gl.uniform2f(bgL.u_offset, offX, offY);
    gl.uniform1f(bgL.u_zoom, zoom);
    gl.uniform2f(bgL.u_j0, 0.0, 0.0);
    gl.uniform1f(bgL.u_dayMix, dayMix);
    gl.uniform2f(bgL.u_light, effLx, effLy);
    gl.uniform1f(bgL.u_slitMix, slitMix);
    gl.uniform1f(bgL.u_dotScale, DOT_SCALE);
    const drift = dotDrift(ambientT);
    gl.uniform2f(bgL.u_dotDrift, drift[0], drift[1]);
    gl.uniform1f(bgL.u_time, ambientT);
    gl.uniform1f(bgL.u_voidOpen, voidCur);
    gl.uniform1f(bgL.u_groundY, groundScreenY);
    gl.uniform1f(bgL.u_isNarrow, isNarrow ? 1.0 : 0.0);
    gl.drawArrays(gl.TRIANGLES, 0, 3);

    // Pass 2: Tight scissored exact v18.0 velvet matte obsidian Mobius ring
    const rect = computeSculptureRect(inv, zoom, shiftX, shiftY, tw, th);
    gl.bindFramebuffer(gl.FRAMEBUFFER, ctx.sculpFbo);
    gl.drawBuffers([gl.COLOR_ATTACHMENT0, gl.COLOR_ATTACHMENT1]);
    gl.viewport(0, 0, tw, th);

    if (scaleChanged || !ctx.prevRect) {
      gl.disable(gl.SCISSOR_TEST);
      gl.clearBufferfv(gl.COLOR, 0, [0, 0, 0, 0]);
      gl.clearBufferfv(gl.COLOR, 1, [0, 0, 0, 0]);
      gl.enable(gl.SCISSOR_TEST);
    } else {
      const clr = [
        Math.min(ctx.prevRect[0], rect[0]),
        Math.min(ctx.prevRect[1], rect[1]),
        Math.min(ctx.capW, Math.max(ctx.prevRect[2], rect[2])),
        Math.min(ctx.capH, Math.max(ctx.prevRect[3], rect[3])),
      ];
      gl.scissor(clr[0], clr[1], Math.max(0, clr[2] - clr[0]), Math.max(0, clr[3] - clr[1]));
      gl.clearBufferfv(gl.COLOR, 0, [0, 0, 0, 0]);
      gl.clearBufferfv(gl.COLOR, 1, [0, 0, 0, 0]);
    }

    const rw = rect[2] - rect[0], rh = rect[3] - rect[1];
    if (rw > 0 && rh > 0) {
      gl.scissor(rect[0], rect[1], rw, rh);
      gl.useProgram(progSculp);
      gl.activeTexture(gl.TEXTURE1);
      gl.bindTexture(gl.TEXTURE_2D, envTex);
      gl.uniform4f(scL.u_rect, rect[0] / tw, rect[1] / th, rect[2] / tw, rect[3] / th);
      gl.uniform1i(scL.u_envTex, 1);
      gl.uniform1f(scL.u_envHdr, envHdr ? 1.0 : 0.0);
      gl.uniform2f(scL.u_res, tw, th);
      gl.uniform2f(scL.u_offset, offX, offY);
      gl.uniform1f(scL.u_zoom, zoom);
      gl.uniform2f(scL.u_prevShift, ctx.prevShift[0], ctx.prevShift[1]);
      gl.uniform1f(scL.u_prevZoom, ctx.prevZoom);
      gl.uniformMatrix3fv(scL.u_rotMat, false, rot);
      gl.uniformMatrix3fv(scL.u_invRotMat, false, inv);
      gl.uniformMatrix3fv(scL.u_prevInvRotMat, false, ctx.prevInvRot);
      const ta = 0.26;
      gl.uniform2f(scL.u_twistCS, Math.cos(ta), Math.sin(ta));
      gl.uniform2f(scL.u_j0, jx, jy);
      gl.uniform1i(scL.u_zero, 0);
      gl.uniform1f(scL.u_dayMix, dayMix);
      gl.uniform2f(scL.u_light, effLx, effLy);
      gl.uniform1f(scL.u_slitMix, slitMix);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    }
    ctx.prevRect = rect;
    gl.disable(gl.SCISSOR_TEST);

    const padU = 4 / tw, padV = 4 / th;
    const sU0 = Math.max(0, rect[0] / tw - padU);
    const sV0 = Math.max(0, rect[1] / th - padV);
    const sU1 = Math.min(1, rect[2] / tw + padU);
    const sV1 = Math.min(1, rect[3] / th + padV);

    // Pass 3: Zero-ghosting TAAU
    const bhCx = (shiftX * minDim + 0.5 * tw) / tw;
    const bhCy = (shiftY * minDim + 0.5 * th) / th;
    const writeHist = 1 - ctx.histIdx;
    gl.bindFramebuffer(gl.FRAMEBUFFER, ctx.histFbo[writeHist]);
    gl.viewport(0, 0, ctx.outW, ctx.outH);
    gl.useProgram(progTaau);
    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, ctx.bgTex);
    gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, ctx.sculpTex);
    gl.activeTexture(gl.TEXTURE2); gl.bindTexture(gl.TEXTURE_2D, ctx.motionTex);
    gl.activeTexture(gl.TEXTURE3); gl.bindTexture(gl.TEXTURE_2D, ctx.histTex[ctx.histIdx]);
    gl.uniform1i(tL.u_bgTex, 0);
    gl.uniform1i(tL.u_sculpTex, 1);
    gl.uniform1i(tL.u_motionTex, 2);
    gl.uniform1i(tL.u_histTex, 3);
    gl.uniform2f(tL.u_traceRes, tw, th);
    gl.uniform2f(tL.u_capRes, ctx.capW, ctx.capH);
    gl.uniform2f(tL.u_outRes, ctx.outW, ctx.outH);
    gl.uniform4f(tL.u_sculpRectUV, sU0, sV0, sU1, sV1);
    gl.uniform2f(tL.u_j0, jx, jy);
    gl.uniform1f(tL.u_reset, (!ctx.historyValid || scaleChanged) ? 1.0 : 0.0);
    gl.uniform1f(tL.u_moving, 1.0);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    ctx.histIdx = writeHist;
    ctx.historyValid = true;

    // Pass 4: Pure Terrain-Adaptive RCAS + Inter-Layer Mist + 2.5D Foreground Cliff Occlusion
    // Renders into temporary worldFbo during Morris-Thorne wormhole transit (welded 100% before lensing), or directly to screen after handoff.
    gl.bindFramebuffer(gl.FRAMEBUFFER, useWormhole ? ctx.worldFbo : null);
    gl.viewport(0, 0, ctx.outW, ctx.outH);
    gl.useProgram(progRcas);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, ctx.histTex[ctx.histIdx]);
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, heroBgTex);
    gl.activeTexture(gl.TEXTURE2);
    gl.bindTexture(gl.TEXTURE_2D, bgDepthTex);
    gl.activeTexture(gl.TEXTURE3);
    gl.bindTexture(gl.TEXTURE_2D, ctx.sculpTex);
    gl.activeTexture(gl.TEXTURE4);
    gl.bindTexture(gl.TEXTURE_2D, cliffTex);
    gl.uniform1i(rL.u_tex, 0);
    gl.uniform1i(rL.u_heroBgTex, 1);
    gl.uniform1i(rL.u_bgDepthTex, 2);
    gl.uniform1i(rL.u_sculpTex, 3);
    gl.uniform1i(rL.u_cliffTex, 4);
    gl.uniform1f(rL.u_heroBgReady, heroBgReady);
    gl.uniform1f(rL.u_heroBgAspect, heroBgAspect);
    gl.uniform2f(rL.u_res, ctx.outW, ctx.outH);
    gl.uniform2f(rL.u_sculpScale, tw / Math.max(1, ctx.capW), th / Math.max(1, ctx.capH));
    gl.uniform4f(rL.u_sculpRectUV, sU0, sV0, sU1, sV1);
    gl.uniform1f(rL.u_sharp, 0.12);
    gl.uniform1f(rL.u_dayMix, dayMix);
    gl.uniform1f(rL.u_voidOpen, voidCur);
    gl.uniform1f(rL.u_time, ambientT);
    gl.uniform2f(rL.u_bhCenterUV, bhCx, bhCy);
    gl.uniform2f(rL.u_light, effLx, effLy);
    gl.uniform1f(rL.u_swFast, isSoftwareGL ? 1.0 : 0.0);
    gl.uniform1f(rL.u_groundY, groundScreenY);
    gl.uniform1f(rL.u_isNarrow, isNarrow ? 1.0 : 0.0);
    gl.drawArrays(gl.TRIANGLES, 0, 3);

    ctx.prevInvRot = inv;
    ctx.prevShift = [shiftX, shiftY];
    ctx.prevZoom = zoom;
    }

    // Pass W1 & W2: Morris-Thorne 3D Geodesic Wormhole (strictly decoupled; freed immediately at l0 >= 22.0)
    if (useWormhole) {
      if (Math.abs(wormL0 - lastWormL0) > 1e-5) {
        gl.bindFramebuffer(gl.FRAMEBUFFER, ctx.rayFbo);
        gl.viewport(0, 0, WORM_N, 1);
        gl.useProgram(progWormRays);
        gl.uniform1f(wrL.uL0, wormL0);
        gl.uniform1f(wrL.uRho, WORM_RHO);
        gl.uniform1f(wrL.uA, WORM_A);
        gl.uniform1f(wrL.uM, WORM_M);
        gl.uniform1f(wrL.uN, WORM_N);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        lastWormL0 = wormL0;
      }
      gl.bindFramebuffer(gl.FRAMEBUFFER, null);
      gl.viewport(0, 0, ctx.outW, ctx.outH);
      gl.useProgram(progWormView);
      gl.activeTexture(gl.TEXTURE0);
      gl.bindTexture(gl.TEXTURE_2D, ctx.rayTex);
      gl.activeTexture(gl.TEXTURE1);
      gl.bindTexture(gl.TEXTURE_2D, ctx.worldTex);
      gl.activeTexture(gl.TEXTURE2);
      gl.bindTexture(gl.TEXTURE_2D, heroBgTex);
      const aspect = ctx.outW / Math.max(1, ctx.outH);
      gl.uniform1i(wvL.u_rayTex, 0);
      gl.uniform1i(wvL.u_worldTex, 1);
      gl.uniform1i(wvL.u_heroBgTex, 2);
      gl.uniform1f(wvL.u_n, WORM_N);
      gl.uniform2f(wvL.u_tan, WORM_TAN_Y * aspect, WORM_TAN_Y);
      gl.uniform1f(wvL.u_pix, (2.0 * WORM_TAN_Y) / Math.max(1, ctx.outH));
      gl.uniform1f(wvL.u_l0, wormL0);
      gl.uniform1f(wvL.u_plateMix, worldReadyMix);
      gl.uniform1f(wvL.u_viewAspect, aspect);
      gl.uniform1f(wvL.u_bgAspect, heroBgAspect);
      gl.uniform1f(wvL.u_time, ambientT);
      gl.drawArrays(gl.TRIANGLES, 0, 3);

      if (wormFlightStarted && wormL0 >= 22.0) {
        wormholeActive = false;
        releaseWormholeTargets();
      }
    }

    ctx.frameIdx++;
    ctx.presented = true;

    const ms = performance.now() - tStart;
    if (ctx.frameTimesMs.length < 180) ctx.frameTimesMs.push(ms);
    if (!firstFrameMs) {
      firstFrameMs = Math.round(performance.now() - BOOT_T0);
      canvas.classList.add('is-live');
      if (onReady) onReady({ firstFrameMs, rendererName, outW: ctx.outW, outH: ctx.outH });
      // Kick off the 5 heavy raymarching shaders in parallel while the hero plates finish downloading
      kickMainProgs();
    }
  };

  let lastT = performance.now();
  let inLoop = false;
  const loop = (now) => {
    rafId = 0;
    if (contextFailed || deterministicMode || paused || document.hidden) return;
    const dt = Math.min(0.05, Math.max(0.001, (now - lastT) / 1000));
    lastT = now;
    inLoop = true;
    try {
      renderStep(dt);
    } finally {
      inLoop = false;
    }
    if (contextFailed) return;
    if (dirtyFrames > 0) dirtyFrames--;
    if (!rafId && (!reducedMotion || dirtyFrames > 0 || !isSettled())) {
      rafId = requestAnimationFrame(loop);
    }
  };
  const wake = (extraFrames = 2) => {
    if (extraFrames > dirtyFrames) dirtyFrames = extraFrames;
    if (inLoop || contextFailed || deterministicMode || paused || document.hidden || rafId) return;
    lastT = performance.now();
    rafId = requestAnimationFrame(loop);
  };

  if (reducedMotionMQ && reducedMotionMQ.addEventListener) {
    reducedMotionMQ.addEventListener('change', (e) => {
      reducedMotion = !!e.matches;
      wake(2);
    });
  }
  document.addEventListener('visibilitychange', () => {
    if (document.hidden) stopLoop();
    else wake(2);
  });
  window.addEventListener('resize', () => wake(2), { passive: true });

  // Render immediately at ~40ms in 3D starfield gliding toward the Morris-Thorne wormhole orb (0 KB image dependency!)
  // Start full throat transit the instant both basalt plates upload to GPU.
  const triggerPortalExit = () => {
    if (wormholeActive && !wormFlightStarted) {
      wormFlightStarted = true;
      wormFlightStartL0 = wormL0;
      wormElapsed = 0.0;
    }
    ctx.historyValid = false;
    if (!portalNotified) {
      portalNotified = true;
      if (onPortalOpen) onPortalOpen({ webgl: true, reducedMotion: reducedMotion || !canWormhole, skippedWarp: !!skipWarp });
    }
    if (reducedMotion || !canWormhole) renderStep(0.016);
    // Deep space keeps moving (dots, floating ring) even when the wormhole entry was skipped;
    // reduced motion stays on one frame, and wake() does nothing while paused or hidden.
    if (!reducedMotion) wake(2);
  };

  if (skipWarp && voidCur > 0.5) {
    // Opened in deep space: the first frame needs no daylight plate. Draw it now, repaint when they land
    // (reduced motion: one frame, and only if daylight shows by then).
    triggerPortalExit();
    imgPromise.then(() => {
      platesReady = true;
      platesReadyAt = performance.now();
      if (!reducedMotion) wake(2);
      else if (voidCur < 0.99) renderStep(0);
    });
  } else if (reducedMotion || !canWormhole) {
    await imgPromise;
    platesReady = true;
    platesReadyAt = performance.now();
    triggerPortalExit();
  } else {
    renderStep(0.016);
    if (!contextFailed && !paused && !document.hidden) {
      lastT = performance.now();
      rafId = requestAnimationFrame(loop);
    }
    imgPromise.then(() => {
      platesReady = true;
      platesReadyAt = performance.now();
      if (mainProgsCompiled()) triggerPortalExit();
      else wake(2);
    });
  }

  window.addEventListener('pointermove', (e) => {
    if (reducedMotion) return;
    const nx = (e.clientX / Math.max(1, window.innerWidth)) * 2 - 1;
    const ny = (e.clientY / Math.max(1, window.innerHeight)) * 2 - 1;
    const lx = Math.max(-0.85, Math.min(0.85, nx * 0.55));
    const ly = Math.max(-0.85, Math.min(0.85, -ny * 0.45));
    if (Math.abs(lx - lightTarget[0]) < 1e-4 && Math.abs(ly - lightTarget[1]) < 1e-4) return;
    lightTarget[0] = lx;
    lightTarget[1] = ly;
    wake(reducedMotion ? 1 : 2);
  }, { passive: true });

  return {
    setVoidTarget(v, snap = false) {
      const nv = Math.max(0, Math.min(1, v));
      if (nv === voidTarget && (!snap || voidCur === nv)) return;
      voidTarget = nv;
      if (snap) {
        voidCur = voidTarget; voidVel = 0;
        if (W && W.brand_snap_scroll) W.brand_snap_scroll(voidCur);
      }
      wake(reducedMotion ? 1 : 2);
    },
    setPaused(p) {
      const np = !!p;
      if (np === paused) return;
      paused = np;
      if (paused) stopLoop();
      else wake(reducedMotion ? 1 : 2);
    },
    stepDeterministic(dt = 1 / 60) {
      deterministicMode = true;
      stopLoop();
      renderStep(dt);
    },
    // Test hook: draw one frame at ambient time t (s) and return the luminance of a centred
    // probe (mean, standard deviation, share of bright pixels) read straight from the frame.
    probeAt(t) {
      deterministicMode = true;
      stopLoop();
      ambientT = Math.max(0, +t || 0);
      renderStep(0);
      const w = gl.drawingBufferWidth, h = gl.drawingBufferHeight;
      const pw = Math.max(1, Math.floor(w * 0.6)), ph = Math.max(1, Math.floor(h * 0.6));
      const px = new Uint8Array(pw * ph * 4);
      gl.readPixels(Math.floor((w - pw) / 2), Math.floor((h - ph) / 2), pw, ph, gl.RGBA, gl.UNSIGNED_BYTE, px);
      let sum = 0, sum2 = 0, bright = 0;
      const n = pw * ph;
      for (let i = 0; i < n; i++) {
        const l = 0.2126 * px[i * 4] + 0.7152 * px[i * 4 + 1] + 0.0722 * px[i * 4 + 2];
        sum += l; sum2 += l * l;
        if (l > 40) bright++;
      }
      const mean = sum / n;
      return { t: ambientT, drift: dotDrift(ambientT), mean: +mean.toFixed(3), std: +Math.sqrt(Math.max(0, sum2 / n - mean * mean)).toFixed(3), bright: +(bright / n).toFixed(5) };
    },
    replayWarp() {
      if (!canWormhole) return;
      wormholeActive = true;
      wormFlightStarted = true;
      wormL0 = -5.36;
      wormFlightStartL0 = -5.36;
      wormElapsed = 0.0;
      worldReadyMix = 0.0;
      lastWormL0 = 1e9;
      ctx.historyValid = false;
      wake(2);
    },
    settleWarp() {
      wormholeActive = false;
      wormFlightStarted = true;
      wormL0 = 22.0;
      wormElapsed = 2.0;
      worldReadyMix = 1.0;
      releaseWormholeTargets();
      ctx.historyValid = false;
      renderStep(1 / 60);
    },
    waitPlates: () => imgPromise,
    getStats() {
      const arr = ctx.frameTimesMs.slice().sort((a, b) => a - b);
      const med = arr.length ? arr[Math.floor(arr.length / 2)] : 0;
      const p95 = arr.length ? arr[Math.min(arr.length - 1, Math.floor(arr.length * 0.95))] : 0;
      return {
        rendererName,
        outW: ctx.outW,
        outH: ctx.outH,
        dpr: ctx.dpr,
        firstFrameMs,
        medianFrameMs: +med.toFixed(2),
        p95FrameMs: +p95.toFixed(2),
        frames: ctx.frameIdx,
        voidCur: +voidCur.toFixed(3),
        ambientT: +ambientT.toFixed(3),
        skippedWarp: !!skipWarp,
        ring: ctx.ringPose ? { ...ctx.ringPose } : null,
        wormL0: +wormL0.toFixed(3),
        wormholeActive,
        portalOpen: wormholeActive ? +(Math.min(1, wormElapsed / 1.85)).toFixed(3) : 1,
        rafActive: rafId !== 0,
        reducedMotion,
      };
    },
  };
}
