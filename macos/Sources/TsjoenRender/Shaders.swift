/// Metal source, compiled once at launch (about 30 ms), so no Metal Toolchain is needed to build.
/// Colours are linear Display P3 with premultiplied alpha; values above 1 are brighter than white.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Corner { float4 position [[position]]; float2 uv; };

vertex Corner full_vertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return { float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv };
}

static float hash(float2 p) {
    return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453);
}

// ---- Backdrop: a dark room that the music lights up ------------------------------------------

struct Backdrop { float4 base; float4 a; float4 b; float2 size; float2 level; float time; float strength; };

static float noise2(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3 - 2 * f);
    return mix(mix(hash(i), hash(i + float2(1, 0)), f.x),
               mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), f.x), f.y);
}

fragment float4 backdrop_fragment(Corner in [[stage_in]], constant Backdrop &u [[buffer(0)]]) {
    float aspect = u.size.x / max(u.size.y, 1.0);
    float2 p = float2(in.uv.x * aspect, in.uv.y);
    // Slow drift, like haze in a room.
    float haze = noise2(p * 1.6 + float2(u.time * 0.03, -u.time * 0.02)) * 0.6
               + noise2(p * 3.7 - float2(u.time * 0.02, u.time * 0.03)) * 0.4;
    float2 pa = p - float2(aspect * 0.16, 0.40), pb = p - float2(aspect * 0.84, 0.40);
    float ga = exp(-dot(pa, pa) * 4.2), gb = exp(-dot(pb, pb) * 4.2);
    float3 c = u.base.rgb;
    c += u.a.rgb * ga * (0.35 + haze) * u.level.x * u.strength;
    c += u.b.rgb * gb * (0.35 + haze) * u.level.y * u.strength;
    c *= 1.0 - 0.35 * smoothstep(0.55, 1.1, in.uv.y);
    // Dither, because dark gradients band easily.
    c += (hash(in.position.xy + fract(u.time)) - 0.5) / 700.0;
    return float4(max(c, 0), 1);
}

// ---- Waveform ---------------------------------------------------------------------------------

struct Wave {
    float4 low, mid, high;
    float4 parts;      // music, voice, drums, bass: 1 on, 0 off
    float2 size;
    float centre;      // bin under the playhead
    float per_pixel;   // bins per pixel
    float playhead;    // x of the playhead in pixels
    float past;        // brightness of what has been played
    float headroom;    // brightness the display has left above white
    float reveal;      // pixels from the playhead that are drawn
    float pulse;       // bass level, lifts the glow
    float gain;        // lets every track use the full height
    float beat_bin;    // bin of a beat near the playhead
    float bins_per_beat; // 0 without a beatgrid
    uint count;
    uint levels;
    uint style;        // 0 mirrored, 1 standing on the bottom edge
    uint separated;    // 1: the bins hold bass, rest of the music, drums and voice
    uint look;         // 0 moonlight, 1 stem lanes, 2 bass below, 3 beat blocks, 4 body and peaks, 5 neon
    uint offsets[20];
};

// Puts a layer of colour `c` with coverage `a` over what is there (premultiplied).
static void over(thread float3 &col, thread float &alpha, float3 c, float a) {
    col = c * a + col * (1 - a);
    alpha = a + alpha * (1 - a);
}

// A part that is switched off stays as a grey shadow of itself.
static float3 dimmed(float3 c, float on) {
    float grey = dot(c, float3(0.3, 0.5, 0.2)) * 0.55;
    return mix(float3(grey), c, on);
}

static float4 bin(const device uint *data, constant Wave &u, uint level, int i) {
    int count = int(u.count >> level);
    if (i < 0 || i >= max(count, 1)) return 0;
    return unpack_unorm4x8_to_float(data[u.offsets[level] + uint(i)]);
}

static float4 bins_at(const device uint *data, constant Wave &u, uint level, float x) {
    float s = x / float(1u << level) - 0.5;
    int i = int(floor(s));
    float f = s - floor(s);
    return mix(bin(data, u, level, i), bin(data, u, level, i + 1), f * f * (3 - 2 * f));
}

fragment float4 wave_fragment(Corner in [[stage_in]], constant Wave &u [[buffer(0)]],
                              const device uint *data [[buffer(1)]]) {
    float px = in.uv.x * u.size.x;
    float dx = px - u.playhead;
    float x = u.centre + dx * u.per_pixel;
    if (u.count == 0 || abs(dx) > u.reveal) return 0;
    float lod = clamp(log2(max(u.per_pixel, 1.0)), 0.0, float(u.levels - 1));
    uint level = uint(lod);
    uint next = min(level + 1, u.levels - 1);
    float4 v = mix(bins_at(data, u, level, x), bins_at(data, u, next, x), fract(lod));
    float y = u.style == 0 ? abs(in.uv.y * 2 - 1) : 1 - in.uv.y;
    float aa = (u.style == 0 ? 2.0 : 1.0) / u.size.y * 1.2;
    float3 c = 0;
    float a = 0;
    float top = 0;

    float g = u.gain;
    uint look = u.style == 0 ? u.look : 0;
    // Filled shapes get the moonlight finish; lines and lanes bring their own light.
    bool filled = true;
    float3 bright = mix(u.mid.rgb, u.high.rgb, 0.3);
    float3 opposite = max3(bright.r, bright.g, bright.b) + min3(bright.r, bright.g, bright.b) - bright;
    float3 voice = mix(opposite, float3(1), 0.25);
    float3 veil = mix(u.low.rgb, float3(dot(u.low.rgb, float3(0.3, 0.5, 0.2))), 0.6);

    if (look == 1 && u.separated == 1) {
        // Stem lanes: drums, bass, voice and the rest of the music, each in a row of its own.
        float rows = 4;
        float row = clamp(floor(in.uv.y * rows), 0.0, rows - 1);
        float ry = abs(fract(in.uv.y * rows) * 2 - 1);
        float raa = 2.0 * rows / u.size.y * 1.2;
        float value = row == 0 ? v.z : row == 1 ? v.x : row == 2 ? v.w : v.y;
        float on = row == 0 ? u.parts.z : row == 1 ? u.parts.w : row == 2 ? u.parts.y : u.parts.x;
        float3 colour = row == 0 ? bright : row == 1 ? u.low.rgb : row == 2 ? voice : mix(veil, float3(0.8), 0.15);
        float hh = pow(saturate(value * g * 1.15), 1.25) * 0.86;
        float cover = smoothstep(hh + raa, hh - raa, ry);
        float inner = saturate(1 - ry / max(hh, 1e-3));
        c = dimmed(colour * (0.55 + 0.55 * inner), on) * cover * mix(0.30, 1.0, on);
        a = cover * mix(0.35, 1.0, on);
        // A faint centre line keeps an empty row readable as a row.
        float line = smoothstep(raa * 0.6, 0.0, ry) * 0.10;
        c += colour * line * (1 - a);
        a = max(a, line);
        y = ry;
        top = hh;
        filled = false;
    } else if (u.separated == 1) {
        // Bass is the body in the deck's deep colour, the rest of the music a grey veil behind it,
        // drums sharp strokes in its bright colour, and the voice a line in the opposite colour.
        float4 h = float4(pow(saturate(v.x * g), 1.45) * 0.80, pow(saturate(v.y * g), 1.45) * 0.86,
                          pow(saturate(v.z * g), 2.1) * 0.96, pow(saturate(v.w * g), 1.25) * 0.40);
        float4 cover = smoothstep(h + aa, h - aa, float4(y));
        float4 inner = saturate(1 - y / max(h, 1e-3));
        over(c, a, dimmed(veil * (0.30 + 0.25 * inner.y), u.parts.x), cover.y * mix(0.18, 0.50, u.parts.x));
        over(c, a, dimmed(u.low.rgb * (0.40 + 0.55 * inner.x), u.parts.w), cover.x * mix(0.25, 1.0, u.parts.w));
        over(c, a, dimmed(bright * (0.70 + 0.30 * inner.z), u.parts.z), cover.z * mix(0.18, 0.92, u.parts.z));
        over(c, a, dimmed(voice * (0.80 + 0.25 * inner.w), u.parts.y), cover.w * mix(0.15, 0.95, u.parts.y));
        // The voice glows a little beyond its edge.
        c += voice * exp(-max(y - h.w, 0.0) * 40.0) * h.w * 0.4 * u.parts.y * (1 - cover.w);
        top = max(max(h.x * u.parts.w, h.y * u.parts.x), h.z * u.parts.z);
    } else if (look == 2) {
        // Bass grows down from the middle, mids and highs grow up.
        float3 h = pow(saturate(v.xyz * g), 1.45) * float3(0.96, 0.86, 0.66);
        float ys = in.uv.y * 2 - 1;
        y = abs(ys);
        if (ys > 0) {
            float cover = smoothstep(h.x + aa, h.x - aa, y);
            float inner = saturate(1 - y / max(h.x, 1e-3));
            c = u.low.rgb * (0.45 + 0.75 * inner) * cover;
            a = cover;
            top = h.x;
        } else {
            float2 cover = smoothstep(h.yz + aa, h.yz - aa, float2(y));
            float2 inner = saturate(1 - y / max(h.yz, 1e-3));
            c = u.mid.rgb * (0.55 + 0.6 * inner.x) * cover.x;
            a = cover.x;
            c = mix(c, u.high.rgb * (0.75 + 0.5 * inner.y), cover.y * 0.85);
            a = max(a, cover.y);
            top = max(h.y, h.z);
        }
        // The middle line, where the two halves meet.
        float mid_line = smoothstep(aa, 0.0, y) * 0.25;
        c += u.mid.rgb * mid_line * (1 - a);
        a = max(a, mid_line);
    } else if (look == 3) {
        // Beat blocks: one block per sixteenth of a beat, as loud as the loudest moment in it, in
        // the colour of the band that leads there.
        float span = u.bins_per_beat > 0 ? u.bins_per_beat / 4 : 18.0;
        float k = floor((x - u.beat_bin) / span);
        float from = u.beat_bin + k * span;
        uint bl = min(uint(max(log2(max(span / 4, 1.0)), 0.0)), u.levels - 1);
        float4 m = 0;
        for (int i = 0; i < 4; i++) m = max(m, bins_at(data, u, bl, from + (float(i) + 0.5) * span / 4));
        float3 h3 = pow(saturate(m.xyz * g), 1.45) * float3(0.94, 0.80, 0.62);
        float hb = max(h3.x, max(h3.y, h3.z));
        float wide = span / max(u.per_pixel, 1e-3);
        float within = (x - from) / max(u.per_pixel, 1e-3);
        float gap = clamp(wide * 0.16, 1.0, 3.0);
        float edge = min(within, wide - within);
        float cover = smoothstep(hb + aa, hb - aa, y) * smoothstep(gap * 0.5, gap * 0.5 + 1.0, edge);
        float3 w = m.xyz * m.xyz;
        w /= max(w.x + w.y + w.z, 1e-4);
        float inner = saturate(1 - y / max(hb, 1e-3));
        c = (u.low.rgb * w.x + u.mid.rgb * w.y + u.high.rgb * w.z) * (0.55 + 0.6 * inner) * cover;
        a = cover;
        top = hb;
    } else if (look == 4) {
        // Body and peaks: the average loudness as a solid body, the peaks as a line around it.
        float3 h = pow(saturate(v.xyz * g), 1.45) * float3(0.94, 0.74, 0.50);
        float peak = max(h.x, max(h.y, h.z));
        float body = min(pow(saturate(v.w * g * 1.2), 1.45) * 0.92, peak);
        float cover = smoothstep(body + aa, body - aa, y);
        float inner = saturate(1 - y / max(body, 1e-3));
        c = mix(u.low.rgb, u.mid.rgb, 0.35 + 0.4 * inner) * (0.55 + 0.45 * inner) * cover;
        a = cover;
        float between = smoothstep(peak + aa, peak - aa, y) * (1 - cover) * 0.20;
        c += u.mid.rgb * between;
        a = max(a, between);
        float width = 1.4 * 2.0 / u.size.y + abs(dfdx(peak));
        float edge = 1 - smoothstep(0.0, width, abs(y - peak));
        c = mix(c, bright * 1.1, edge);
        a = max(a, edge);
        top = peak;
    } else if (look == 5) {
        // Neon: each band as a thin glowing line, with only a breath of fill.
        float3 h = pow(saturate(v.xyz * g), 1.45) * float3(0.94, 0.74, 0.50);
        float3 colours[3] = { u.low.rgb, u.mid.rgb, mix(u.high.rgb, bright, 0.4) };
        float px2 = 2.0 / u.size.y;
        for (int i = 0; i < 3; i++) {
            float d = abs(y - h[i]);
            float width = 1.3 * px2 + abs(dfdx(h[i]));
            float core = 1 - smoothstep(0.0, width, d);
            float glow = exp(-d / (7.0 * px2)) * 0.30;
            c += colours[i] * (core * 1.1 + glow);
            a = max(a, max(core, glow * 0.6));
        }
        float fill = smoothstep(h.x + aa, h.x - aa, y) * 0.07;
        c += u.low.rgb * fill;
        a = max(a, fill);
        top = max(h.x, max(h.y, h.z));
        filled = false;
    } else {
        // Stored values are square roots; this exponent keeps kicks tall and noise low.
        float3 h = pow(saturate(v.xyz * g), 1.45) * (u.style == 0 ? float3(0.94, 0.74, 0.50) : float3(0.96, 0.62, 0.30));
        float3 cover = smoothstep(h + aa, h - aa, float3(y));
        float3 inner = saturate(1 - y / max(h, 1e-3));
        c = u.low.rgb * cover.x * (0.42 + 0.75 * inner.x);
        a = cover.x;
        c = mix(c, u.mid.rgb * (0.55 + 0.6 * inner.y), cover.y * 0.82);
        c = mix(c, u.high.rgb * (0.75 + 0.5 * inner.z), cover.z * 0.85);
        a = max(a, max(cover.y, cover.z));
        top = max(h.x, max(h.y, h.z));
    }

    // Moonlight: the tips fade out, and light spills softly out of the loud parts.
    if (u.style == 0 && filled) {
        float fade = mix(1.0, 0.55, smoothstep(0.15, 1.0, y));
        c *= fade;
        a *= mix(1.0, 0.8, smoothstep(0.15, 1.0, y));
    }
    if (filled) {
        float spill = exp(-max(y - top, 0.0) * 5.0) * top * top;
        c += u.low.rgb * spill * (1 - a) * (0.16 + 0.30 * u.pulse);
    }

    float near = exp(-dx * dx / (u.size.x * u.size.x * 0.0012));
    float light = 1 + near * (0.35 + 0.9 * u.pulse) * v.x * min(u.headroom - 1, 1.5);
    light *= dx < 0 ? u.past : 1.0;
    light *= smoothstep(u.reveal, u.reveal - 60.0, abs(dx));
    if (u.style == 0) {
        light *= smoothstep(0.0, 0.16, in.uv.x) * smoothstep(1.0, 0.84, in.uv.x);
    }
    c *= light;
    // Brighter, but never past what the display shows: a colour pushed beyond it turns white.
    float brightest = max3(c.r, c.g, c.b);
    c *= min(1.0, min(u.headroom, 1.25) / max(brightest, 1e-3));
    return float4(c, a * 0.9 * min(light, 1.0));
}

// ---- Rounded rectangles: grid lines, markers, meters ------------------------------------------

struct Quad { float4 rect; float4 color; float4 color2; float radius; float soft; float2 pad; };
struct QuadOut {
    float4 position [[position]];
    float2 local; float2 half_size;
    float4 color [[flat]]; float4 color2 [[flat]];
    float radius [[flat]]; float soft [[flat]];
};

vertex QuadOut quad_vertex(uint id [[vertex_id]], uint i [[instance_id]],
                           const device Quad *quads [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
    Quad q = quads[i];
    float2 corner = float2(id & 1, id >> 1) * 2 - 1;
    float2 half_size = q.rect.zw * 0.5;
    float2 local = corner * (half_size + q.soft + 1);
    float2 p = (q.rect.xy + half_size + local) / size;
    return { float4(p * float2(2, -2) + float2(-1, 1), 0, 1), local, half_size, q.color, q.color2, q.radius, q.soft };
}

fragment float4 quad_fragment(QuadOut in [[stage_in]]) {
    float2 d = abs(in.local) - in.half_size + in.radius;
    float dist = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - in.radius;
    float cover = in.soft > 0 ? pow(saturate(1 - max(dist, 0.0) / in.soft), 2.5) : saturate(0.5 - dist);
    float t = saturate(in.local.y / max(in.half_size.y, 0.5) * 0.5 + 0.5);
    return mix(in.color, in.color2, t) * cover;
}

// ---- Platter: a record with the artwork as its label ------------------------------------------

struct Platter {
    float4 tint;
    float size, angle, progress, beat, pulse, playing, has_art, headroom;
};

fragment float4 platter_fragment(Corner in [[stage_in]], constant Platter &u [[buffer(0)]],
                                 texture2d<float> art [[texture(0)]]) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float2 p = (in.uv * 2 - 1) * 1.14;
    float r = length(p);
    float aa = 2.3 / u.size;
    float theta = atan2(p.x, -p.y);
    float4 out = 0;

    // Halo.
    float halo = exp(-max(r - 1.0, 0.0) * 26) * (0.05 + 0.40 * u.pulse) * u.playing;
    out += float4(u.tint.rgb * halo, halo * 0.4) * step(1.0, r);

    // Progress ring.
    float ring = smoothstep(aa, 0, abs(r - 0.972) - 0.016);
    float turn = fract(theta / (2 * M_PI_F) + 1);
    float done = smoothstep(0.002, -0.002, turn - u.progress);
    float3 ring_color = mix(float3(0.055), u.tint.rgb * (1 + 0.5 * u.pulse), done);
    out = mix(out, float4(ring_color, 1), ring);

    // Vinyl, with light that stays put while the record turns.
    float disc = smoothstep(0.925 + aa, 0.925 - aa, r);
    float groove = 0.5 + 0.5 * sin(r * 210);
    float band = smoothstep(0.02, 0.0, abs(fract(r * 6.5) - 0.5) - 0.46);
    float sheen = pow(abs(cos(theta - 0.75)), 26.0) + 0.45 * pow(abs(cos(theta + 0.95)), 34.0);
    float3 vinyl = float3(0.0075, 0.0078, 0.0095) + groove * 0.0035;
    vinyl += sheen * (0.030 + 0.030 * groove) * (1 - 0.6 * band) * mix(float3(1), u.tint.rgb, 0.45);
    vinyl *= 0.75 + 0.25 * smoothstep(0.925, 0.86, r);

    // A mark on the record shows that it turns.
    float2 q = float2(cos(u.angle) * p.x + sin(u.angle) * p.y, -sin(u.angle) * p.x + cos(u.angle) * p.y);
    float mark = smoothstep(aa, 0, abs(q.x) - 0.007) * step(q.y, -0.60) * step(-0.89, q.y);
    vinyl = mix(vinyl, u.tint.rgb * (0.8 + 0.8 * u.pulse), mark);

    // Label: 1 is a picture, 2 a drawn label with the size of a real one.
    float edge = u.has_art > 1.5 ? 0.42 : 0.56;
    float label = smoothstep(edge + aa, edge - aa, r);
    float3 paper = mix(u.tint.rgb * 0.30, u.tint.rgb * 0.10, saturate(q.y + 0.5));
    paper *= 1 - 0.35 * smoothstep(aa, 0, abs(r - 0.36) - 0.002);
    if (u.has_art > 0) paper = art.sample(s, q / edge * 0.5 + 0.5).rgb;
    paper *= 0.92 - 0.25 * smoothstep(edge - 0.08, edge, r);
    vinyl = mix(vinyl, paper, label);
    vinyl = mix(vinyl, float3(0.004), smoothstep(0.030 + aa, 0.030 - aa, r));
    out = mix(out, float4(vinyl, 1), disc);

    // The beat travels outwards from the label.
    float wave = smoothstep(0.018, 0.0, abs(r - mix(edge + 0.01, 0.92, u.beat))) * pow(1 - u.beat, 2.2);
    out.rgb += u.tint.rgb * wave * 0.45 * u.playing * step(edge, r) * disc;
    return out;
}
"""
