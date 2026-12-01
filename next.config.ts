import type { NextConfig } from "next";

const SHARP_NATIVE_ASSETS = [
  // sharp 0.35 movió su entrada de lib/index.js a dist/index.{cjs,mjs} y @vercel/nft
  // en Next 16 omite libvips-cpp.so en Linux (Vercel), cayendo a wasm32.
  "./node_modules/@img/sharp-libvips-*/**/*",
  "./node_modules/@img/sharp-linux-*/**/*",
];

const nextConfig: NextConfig = {
  // El PDF de los presupuestos lee el logo del disco cuando no hay imagen de encabezado,
  // y usa sharp para convertir y reducir las fotos del presupuesto en el servidor.
  outputFileTracingIncludes: {
    "/**": ["./src/common/assets/logo/logo-gradient.png"],
    "/api/quotes/**": SHARP_NATIVE_ASSETS,
    "/presupuestos/**": SHARP_NATIVE_ASSETS,
  },
};

export default nextConfig;
