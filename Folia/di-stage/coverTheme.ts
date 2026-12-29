import type { Theme } from '../src/types';
import { extractRepresentativeColorsFromPixels } from '../src/utils/colorPalette';
import {
  adjustLightnessForContrast, getHueDistance, hexToHsl, hslToHex, parseThemeColor, rgbToHex,
} from '../src/utils/themeColorMath';

export interface CoverSwatch {
  color: string;
  population: number;
}

export interface DICoverPalette {
  theme: Theme;
  backgroundTheme: Theme;
  swatches: CoverSwatch[];
}

// Read area, not just vibrancy: a tiny neon label must not recolour the whole cover.
export function coverSwatches(pixels: Uint8ClampedArray | null): CoverSwatch[] {
  if (!pixels) return [];
  const colors = extractRepresentativeColorsFromPixels(pixels, 6);
  if (!colors.length) return [];
  const rgb = colors.map(color => parseThemeColor(color)!);
  const counts = colors.map(() => 0);
  let total = 0;
  for (let index = 0; index + 3 < pixels.length; index += 4) {
    if (pixels[index + 3] < 128) continue;
    let nearest = 0;
    let distance = Infinity;
    for (let candidate = 0; candidate < rgb.length; candidate += 1) {
      const color = rgb[candidate];
      const next = (pixels[index] - color.r) ** 2
        + (pixels[index + 1] - color.g) ** 2 + (pixels[index + 2] - color.b) ** 2;
      if (next < distance) { distance = next; nearest = candidate; }
    }
    counts[nearest] += 1;
    total += 1;
  }
  const swatches = colors.map((color, index) => ({ color, population: counts[index] / total }))
    .filter(swatch => swatch.population > 0)
    .sort((left, right) => right.population - left.population || left.color.localeCompare(right.color));
  // A blue gradient can occupy five median-cut bins. Count those as one family,
  // otherwise a small orange disc can outweigh each blue bin separately.
  const families: CoverSwatch[] = [];
  for (const swatch of swatches) {
    const hsl = hexToHsl(swatch.color)!;
    const family = families.find(candidate => {
      const other = hexToHsl(candidate.color)!;
      const neutral = hsl.s < 0.12 && other.s < 0.12;
      return neutral ? Math.abs(hsl.l - other.l) < 0.14
        : hsl.s >= 0.12 && other.s >= 0.12 && getHueDistance(hsl.h, other.h) < 22;
    });
    if (!family) { families.push({ ...swatch }); continue; }
    const left = parseThemeColor(family.color)!;
    const right = parseThemeColor(swatch.color)!;
    const sum = family.population + swatch.population;
    const weight = swatch.population / sum;
    family.color = rgbToHex({
      r: left.r + (right.r - left.r) * weight,
      g: left.g + (right.g - left.g) * weight,
      b: left.b + (right.b - left.b) * weight,
    });
    family.population = sum;
  }
  return families.sort((left, right) => right.population - left.population
    || left.color.localeCompare(right.color));
}

const shade = (color: string, lightness: number, saturationScale = 1) => {
  const hsl = hexToHsl(color)!;
  return hslToHex({ ...hsl, s: hsl.s * saturationScale, l: lightness });
};

// Stable and cover-led. No random harmony schemes or invented complementary hues.
export function buildDICoverPalette(pixels: Uint8ClampedArray | null = null): DICoverPalette {
  const swatches = coverSwatches(pixels);
  const base = swatches[0] ?? { color: '#62656b', population: 1 };
  const baseHsl = hexToHsl(base.color)!;
  const baseRgb = parseThemeColor(base.color)!;
  const support = swatches.find(swatch => {
    if (swatch.population < 0.06) return false;
    const rgb = parseThemeColor(swatch.color)!;
    return Math.hypot(rgb.r - baseRgb.r, rgb.g - baseRgb.g, rgb.b - baseRgb.b) > 30;
  }) ?? base;
  // A secondary colour's influence follows its area instead of receiving an equal
  // shader slot alongside the dominant colour. Ignore insignificant specks entirely.
  const supportShare = support === base ? 0
    : support.population / (base.population + support.population);
  const supportHsl = hexToHsl(support.color)!;
  const companion = support === base ? base.color
    : hslToHex({ ...supportHsl, s: supportHsl.s * Math.min(1, supportShare * 2) });
  const tertiary = swatches.find(swatch => swatch !== base && swatch !== support
    && swatch.population >= 0.08);
  const tertiaryHsl = tertiary ? hexToHsl(tertiary.color)! : null;
  const thirdColor = tertiary && tertiaryHsl
    ? hslToHex({ ...tertiaryHsl, s: tertiaryHsl.s * Math.min(1, tertiary.population * 6) })
    : base.color;
  const backgroundColor = shade(base.color, 0.055 + baseHsl.l * 0.045, 0.65);
  const accentSource = hexToHsl(support.color)!;
  const accentColor = adjustLightnessForContrast(
    hslToHex({ ...accentSource, l: Math.max(0.58, Math.min(0.72, accentSource.l)) }),
    backgroundColor, 3.2,
  );
  const theme: Theme = {
    name: '封面配色',
    backgroundColor,
    primaryColor: adjustLightnessForContrast(shade(base.color, 0.94, 0.18), backgroundColor, 9),
    secondaryColor: adjustLightnessForContrast(shade(base.color, 0.74, 0.25), backgroundColor, 4.5),
    accentColor,
    fontStyle: 'sans',
    animationIntensity: 'normal',
    provider: 'DI Cover',
    wordColors: [],
    lyricsIcons: [],
  };
  const backdropShade = (color: string) => {
    const hsl = hexToHsl(color)!;
    return shade(color, Math.max(0.12, Math.min(0.63, hsl.l * 0.85)), 0.9);
  };
  return {
    theme,
    // These roles feed ONLY the background. Bright lyric text never becomes a
    // white blob in the fluid, and the album's real cover remains with the lyrics.
    backgroundTheme: {
      ...theme,
      secondaryColor: backdropShade(base.color),
      primaryColor: backdropShade(companion),
      accentColor: backdropShade(thirdColor),
    },
    swatches,
  };
}
