// Turmites canvas shaders — SPEC.md §5: index texture + palette lookup.
//
// Compiled at runtime via `MTLDevice.makeLibrary(source:)` so building the
// app never requires the separately downloaded Metal toolchain component;
// compilation takes a few milliseconds once at launch. The world texture is
// rg8Uint: r = cell symbol, g bit 0 = track. World +y is North; the flip to
// screen space happens in the coordinate mapping here, never in the
// simulation maths (§2.5).
enum ShaderSource {
    static let metal = """
        #include <metal_stdlib>
        using namespace metal;

        struct GridUniforms {
            float2 viewSize;        // drawable pixels
            float2 cameraCenter;    // camera centre in cells RELATIVE to the active level's origin
            float  pixelsPerCell;   // in drawable pixels
            uint   viewMode;        // 0 Symbols, 1 Track, 2 Truchet, 3 Difference (§5.2, §6.4)
            int2   textureOrigin;   // world cell of fine texel (0, 0) — parity only; indexing is relative
            uint   windowSide;      // fine texture side length in texels
            int2   coarseOrigin;    // world cell of coarse texel (0, 0)
            uint   coarseScale;     // cells per coarse texel
            uint   useCoarse;       // 1 = render the overview level
            uint   truchetLeftMask; // bit k = symbol k turns Left (§5.2 Truchet)
            uint   truchetParity;   // (x+y)&1 == parity ⇒ v-class cell
            uint   overlayDiagonals;// 1 = draw hot-cell diagonals (GPST §4)
            uint   trailOverlay;    // 1 = tint recent visits (§5.2 trail-age)
            uint   currentAge;      // low-32 step + 1, matching the age plane
            uint   truchetLeftMaskHi; // bits 32…63 of the Truchet mask (review F166)
            uint   gridLines;       // 1 = draw cell borders at ≥ 8 px/cell (§6.5, review F239)
            float4 trackColor;
            float4 background;
            float4 inkColor;        // overview density tint / Truchet ink
            float4 faintColor;      // Truchet arcs on unvisited cells
            float4 accentColor;     // diagonals overlay / difference cells
        };

        // §6.5 grid lines: a one-pixel line along each cell's left and
        // bottom edge once a cell is at least 8 pixels wide (review F239).
        static float4 gridLine(float4 color, float wx, float wy, constant GridUniforms& u) {
            if (u.gridLines != 1 || u.pixelsPerCell < 8.0) { return color; }
            float fx = (wx - floor(wx)) * u.pixelsPerCell;
            float fy = (wy - floor(wy)) * u.pixelsPerCell;
            if (fx < 1.0 || fy < 1.0) {
                color.rgb = mix(color.rgb, float3(0.45), 0.5);
            }
            return color;
        }

        // §5.2 trail-age: stored = low-32 visit step + 1 (0 = unvisited).
        // Recent visits glow hot and fade over ~26 doublings of age.
        static float3 trailTint(float3 base, uint stored, uint currentAge) {
            if (stored == 0u) { return base; }
            uint age = currentAge - stored;  // wraps correctly across 2^32
            float t = clamp(log2(float(age) + 2.0) / 26.0, 0.0, 1.0);
            float w = 1.0 - t;
            w = 0.85 * w * w;
            return mix(base, float3(0.96, 0.10, 0.72), w);
        }

        vertex float4 fullscreenVertex(uint vid [[vertex_id]]) {
            float2 corners[4] = { {-1, -1}, {1, -1}, {-1, 1}, {1, 1} };
            return float4(corners[vid], 0, 1);
        }

        fragment float4 gridFragment(
            float4 fragCoord [[position]],
            constant GridUniforms &u [[buffer(0)]],
            texture2d<uint> world [[texture(0)]],
            texture2d<uint> coarse [[texture(1)]],
            texture2d<uint> ages [[texture(2)]],
            constant float4 *palette [[buffer(1)]]
        ) {
            // fragCoord is in drawable pixels, origin top-left, +y down.
            // (wx, wy) are cells relative to the active level's origin — the
            // camera centre arrives already relative, so a Float never has
            // to hold an absolute coordinate (far-from-origin precision).
            float wx = u.cameraCenter.x + (fragCoord.x - u.viewSize.x * 0.5) / u.pixelsPerCell;
            float wy = u.cameraCenter.y + (u.viewSize.y * 0.5 - fragCoord.y) / u.pixelsPerCell;

            if (u.useCoarse == 1) {
                // Overview level: density per coarse texel.
                int gx = int(floor(wx));
                int gy = int(floor(wy));
                if (gx < 0 || gy < 0) return u.background;
                uint cx = uint(gx) / u.coarseScale;
                uint cy = uint(gy) / u.coarseScale;
                if (cx >= coarse.get_width() || cy >= coarse.get_height()) {
                    return u.background;
                }
                uint2 d = coarse.read(uint2(cx, cy)).rg;
                float4 color = u.background;
                if (u.viewMode == 1 && d.y > 0) {
                    color = mix(color, u.trackColor, float(d.y) / 255.0);
                }
                if (d.x > 0) {
                    color = mix(color, u.inkColor, float(d.x) / 255.0);
                }
                return color;
            }

            if (u.pixelsPerCell < 1.0) {
                // Minification: several cells land in this pixel. Max-sample
                // the footprint (up to 4×4) so periodic patterns stay crisp
                // instead of aliasing into moiré checkerboards.
                float footprint = 1.0 / u.pixelsPerCell;
                int k = clamp(int(ceil(footprint)), 1, 4);
                uint bestSymbol = 0;
                bool tracked = false;
                bool differs = false;
                uint bestStored = 0;
                for (int j = 0; j < k; j++) {
                    for (int i = 0; i < k; i++) {
                        float sx = wx + ((float(i) + 0.5) / float(k) - 0.5) * footprint;
                        float sy = wy + ((float(j) + 0.5) / float(k) - 0.5) * footprint;
                        int tx = int(floor(sx));
                        int ty = int(floor(sy));
                        if (tx < 0 || ty < 0 || tx >= int(u.windowSide)
                            || ty >= int(u.windowSide)) {
                            continue;
                        }
                        uint2 cell = world.read(uint2(tx, ty)).rg;
                        bestSymbol = max(bestSymbol, cell.x);
                        tracked = tracked || (cell.y & 1);
                        differs = differs || (cell.y & 2);
                        if (u.trailOverlay == 1) {
                            // The freshest visit in the footprint, cheaply:
                            // max is exact while no stamp has wrapped past
                            // currentAge; once one has (every other half
                            // of a 2³² cycle) an old cell can win the
                            // footprint — a sub-pixel approximation, like
                            // bestSymbol beside it.
                            bestStored = max(bestStored, ages.read(uint2(tx, ty)).r);
                        }
                    }
                }
                if (u.viewMode == 3) {
                    if (differs) { return u.accentColor; }
                    float4 agreeing = palette[bestSymbol];
                    if (u.trailOverlay == 1) {
                        agreeing.rgb = trailTint(agreeing.rgb, bestStored, u.currentAge);
                    }
                    return mix(agreeing, u.background, 0.35);
                }
                float4 minified = palette[bestSymbol];
                if (u.viewMode == 1 && bestSymbol == 0 && tracked) {
                    minified = u.trackColor;
                }
                if (u.trailOverlay == 1) {
                    minified.rgb = trailTint(minified.rgb, bestStored, u.currentAge);
                }
                return minified;
            }

            int tx = int(floor(wx));
            int ty = int(floor(wy));
            if (tx < 0 || ty < 0 || tx >= int(u.windowSide) || ty >= int(u.windowSide)) {
                return u.background;
            }
            uint2 cell = world.read(uint2(tx, ty)).rg;

            if (u.viewMode == 2) {
                // Truchet view (§5.2): each cell draws its quarter-arc pair.
                // Orientation A (arcs {N–E, S–W}) ⇔ (symbol turns L) ==
                // (cell is v-class); see TurmiteCore.TruchetSupport.
                // The chessboard class needs the ABSOLUTE cell parity:
                // (a + b) & 1 == (a ^ b) & 1, so fold the origin's parity in
                // without ever forming the absolute coordinate.
                float2 uv = float2(wx - floor(wx), wy - floor(wy));
                // The full 64-bit mask: symbols 32…63 read the high word
                // (review F166); symbols ≥ 64 are never Truchet-eligible.
                uint k = cell.x & 63;
                bool isLeft = ((k < 32u ? (u.truchetLeftMask >> k)
                                        : (u.truchetLeftMaskHi >> (k - 32u))) & 1u) == 1u;
                bool isV = uint((tx ^ ty ^ u.textureOrigin.x ^ u.textureOrigin.y) & 1)
                    == u.truchetParity;
                bool orientA = (isLeft == isV);

                float2 c0 = orientA ? float2(1.0, 1.0) : float2(0.0, 1.0);
                float2 c1 = orientA ? float2(0.0, 0.0) : float2(1.0, 0.0);
                float d0 = fabs(length(uv - c0) - 0.5);
                float d1 = fabs(length(uv - c1) - 0.5);
                float arcDist = min(d0, d1);

                float px = 1.0 / u.pixelsPerCell;                 // one pixel in cells
                float halfWidth = max(0.045, 0.75 * px);
                float alpha = 1.0 - smoothstep(halfWidth - px, halfWidth + px, arcDist);
                float4 stroke = (cell.y & 1) ? u.inkColor : u.faintColor;

                // The trail-age overlay tints the cell's ground in every
                // mode (review F302: it was silently inert in Truchet and
                // Difference view while its texture and plane stayed
                // allocated); only visited cells carry an age, so §5.2's
                // visited/unvisited reading of the arcs is untouched.
                float4 color = u.background;
                if (u.trailOverlay == 1) {
                    color.rgb = trailTint(color.rgb, ages.read(uint2(tx, ty)).r, u.currentAge);
                }
                if (u.overlayDiagonals && (cell.x & 1)) {
                    // Hot cell (GPST §4: even 1-based state): draw the free
                    // diagonal — the one the arcs do not cross.
                    float diag = orientA ? fabs(uv.x + uv.y - 1.0) : fabs(uv.x - uv.y);
                    diag *= 0.70710678;
                    float dAlpha = 1.0 - smoothstep(halfWidth - px, halfWidth + px, diag);
                    color = mix(color, u.accentColor, dAlpha * 0.9);
                }
                return gridLine(mix(color, stroke, alpha), wx, wy, u);
            }

            if (u.viewMode == 3) {
                // Difference view (§6.4): baseline symbols, with cells where
                // the twins disagree flooded in the accent colour.
                if (cell.y & 2) {
                    return gridLine(mix(palette[cell.x], u.accentColor, 0.85), wx, wy, u);
                }
                float4 base = palette[cell.x];
                if (cell.x == 0 && (cell.y & 1)) { base = u.trackColor; }
                if (u.trailOverlay == 1) {
                    base.rgb = trailTint(base.rgb, ages.read(uint2(tx, ty)).r, u.currentAge);
                }
                return gridLine(mix(base, u.background, 0.35), wx, wy, u);  // dim the agreeing world
            }

            float4 fine = palette[cell.x];
            if (u.viewMode == 1 && cell.x == 0 && (cell.y & 1)) {
                fine = u.trackColor;  // visited blank cell — Turk's light grey
            }
            if (u.trailOverlay == 1) {
                fine.rgb = trailTint(fine.rgb, ages.read(uint2(tx, ty)).r, u.currentAge);
            }
            return gridLine(fine, wx, wy, u);
        }

        // Head sprites (§5.1) — instanced oriented triangles, outline + fill.

        struct HeadInstance {
            float2 position;  // world cell centre
            float  angle;     // radians; 0 = North, clockwise for E, S, W
            uint   state;
        };

        struct HeadUniforms {
            float2 viewSize;
            float2 cameraCenter;
            float  pixelsPerCell;
            float  spriteSizePixels;  // ≥ 6 px (§5)
            float4 fill;
            float4 outline;
            uint   tintByState;
        };

        struct HeadVarying {
            float4 position [[position]];
            float4 color;
        };

        static float4 stateTint(uint state) {
            float hue = fract(float(state) * 0.381966);
            float3 k = fract(float3(hue, hue + 2.0 / 3.0, hue + 1.0 / 3.0)) * 6.0 - 3.0;
            float3 rgb = clamp(abs(k) - 1.0, 0.0, 1.0);
            return float4(mix(float3(1.0), rgb, 0.85), 1.0);
        }

        vertex HeadVarying headVertex(
            uint vid [[vertex_id]],
            uint iid [[instance_id]],
            constant HeadInstance *heads [[buffer(0)]],
            constant HeadUniforms &u [[buffer(1)]]
        ) {
            // vid 0–2 = outline arrow (scaled up), vid 3–5 = fill arrow.
            float2 shape[3] = { {0.0, 0.55}, {-0.42, -0.45}, {0.42, -0.45} };
            bool isOutline = vid < 3;
            float2 v = shape[vid % 3] * (isOutline ? 1.35 : 1.0);

            HeadInstance head = heads[iid];
            float c = cos(head.angle);
            float s = sin(head.angle);
            // Unit arrow points +y (North) at angle 0; rotation runs
            // clockwise to match N→E→S→W.
            float2 rotated = float2(v.x * c + v.y * s, -v.x * s + v.y * c);
            float sizeCells = u.spriteSizePixels / u.pixelsPerCell;
            float2 world = head.position + rotated * sizeCells;

            float sx = (world.x - u.cameraCenter.x) * u.pixelsPerCell + u.viewSize.x * 0.5;
            float sy = u.viewSize.y * 0.5 - (world.y - u.cameraCenter.y) * u.pixelsPerCell;

            HeadVarying out;
            out.position = float4(
                sx / u.viewSize.x * 2.0 - 1.0, 1.0 - sy / u.viewSize.y * 2.0, 0, 1);
            out.color = isOutline ? u.outline
                                  : (u.tintByState != 0 ? stateTint(head.state) : u.fill);
            return out;
        }

        fragment float4 headFragment(HeadVarying in [[stage_in]]) {
            return in.color;
        }
        """
}
