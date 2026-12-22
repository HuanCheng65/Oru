import type { ImageMetadata } from "astro";

const files = import.meta.glob<ImageMetadata>("./assets/*/*.avif", { eager: true, import: "default" });

/** The picture `name` of the app, in the language of the page. */
export function shot(lang: string, name: string): ImageMetadata {
  const file = files[`./assets/${lang === "en" ? "en" : "zh"}/${name}.avif`];
  if (!file) throw new Error(`no picture ${name} for ${lang}`);
  return file;
}
