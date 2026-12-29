import { afterEach, describe, expect, it, vi } from 'vitest';
import { buildDICoverPalette, coverSwatches } from './coverTheme';
import { getContrastRatio, getHueDistance, hexToHsl, parseThemeColor } from '../src/utils/themeColorMath';

const pixels = (...blocks: [color: string, count: number, alpha?: number][]) => {
  const values: number[] = [];
  for (const [color, count, alpha = 255] of blocks) {
    const { r, g, b } = parseThemeColor(color)!;
    for (let index = 0; index < count; index += 1) values.push(r, g, b, alpha);
  }
  return new Uint8ClampedArray(values);
};

afterEach(() => vi.restoreAllMocks());

describe('DI cover-led stage palette', () => {
  it('keeps a muted majority ahead of a tiny neon detail', () => {
    const palette = buildDICoverPalette(pixels(['#527e9c', 970], ['#ff00ff', 30]));
    expect(palette.swatches[0]).toEqual({ color: '#527e9c', population: 0.97 });
    const hue = hexToHsl('#527e9c')!.h;
    for (const color of [palette.theme.accentColor, palette.backgroundTheme.primaryColor,
      palette.backgroundTheme.secondaryColor, palette.backgroundTheme.accentColor]) {
      expect(getHueDistance(hexToHsl(color)!.h, hue)).toBeLessThan(3);
    }
  });

  it('retains a dominant neutral area rather than turning a small logo into the whole backdrop', () => {
    const palette = buildDICoverPalette(pixels(['#d8d8d8', 800], ['#c92020', 200]));
    expect(palette.swatches[0].color).toBe('#d8d8d8');
    expect(hexToHsl(palette.backgroundTheme.secondaryColor)!.s).toBe(0);
    expect(hexToHsl(palette.backgroundTheme.primaryColor)!.s)
      .toBeLessThan(hexToHsl('#c92020')!.s * 0.5);
  });

  it('counts multiple shades of the dominant hue together before selecting an accent', () => {
    const swatches = coverSwatches(pixels(['#2f526b', 400], ['#527e9c', 400], ['#d89446', 200]));
    expect(swatches).toHaveLength(2);
    expect(swatches[0].population).toBeCloseTo(0.8);
    expect(getHueDistance(hexToHsl(swatches[0].color)!.h, hexToHsl('#527e9c')!.h)).toBeLessThan(10);
  });

  it('gives a substantial secondary cover colour an accent without inventing another hue', () => {
    const palette = buildDICoverPalette(pixels(['#b84632', 600], ['#346a99', 400]));
    expect(getHueDistance(hexToHsl(palette.theme.accentColor)!.h, hexToHsl('#346a99')!.h))
      .toBeLessThan(3);
  });

  it('keeps monochrome artwork monochrome', () => {
    const palette = buildDICoverPalette(pixels(['#181818', 450], ['#777777', 400], ['#eeeeee', 150]));
    for (const theme of [palette.theme, palette.backgroundTheme]) {
      for (const color of [theme.backgroundColor, theme.primaryColor, theme.secondaryColor, theme.accentColor]) {
        expect(hexToHsl(color)!.s).toBe(0);
      }
    }
  });

  it('retains three substantial cover hues instead of replacing them with a generated harmony', () => {
    const { backgroundTheme } = buildDICoverPalette(
      pixels(['#bb3333', 400], ['#3388bb', 350], ['#bbaa33', 250]),
    );
    const actual = [backgroundTheme.secondaryColor, backgroundTheme.primaryColor, backgroundTheme.accentColor]
      .map(color => hexToHsl(color)!.h);
    for (const color of ['#bb3333', '#3388bb', '#bbaa33']) {
      expect(Math.min(...actual.map(hue => getHueDistance(hue, hexToHsl(color)!.h))))
        .toBeLessThan(3);
    }
  });

  it('is identical on reopening and never consults Math.random', () => {
    vi.spyOn(Math, 'random').mockImplementation(() => { throw new Error('random palette'); });
    const cover = pixels(['#42789c', 500], ['#75818b', 350], ['#d4cbb8', 150]);
    expect(buildDICoverPalette(cover)).toEqual(buildDICoverPalette(cover));
    expect(buildDICoverPalette()).toEqual(buildDICoverPalette(null));
  });

  it('ignores transparent pixels and reports normalised populations', () => {
    const swatches = coverSwatches(pixels(['#527e9c', 900], ['#ff0000', 1000, 0], ['#eee5d0', 100]));
    expect(swatches[0]).toEqual({ color: '#527e9c', population: 0.9 });
    expect(swatches.reduce((sum, swatch) => sum + swatch.population, 0)).toBeCloseTo(1, 12);
    expect(coverSwatches(pixels(['#ff0000', 100, 0]))).toEqual([]);
  });

  for (const color of ['#000000', '#ffffff', '#7a7a7a', '#7e243a', '#344b6b', '#b6a57c']) {
    it(`keeps lyrics readable over a ${color} cover`, () => {
      const { theme } = buildDICoverPalette(pixels([color, 100]));
      expect(getContrastRatio(theme.primaryColor, theme.backgroundColor)).toBeGreaterThanOrEqual(9);
      expect(getContrastRatio(theme.secondaryColor, theme.backgroundColor)).toBeGreaterThanOrEqual(4.5);
      expect(getContrastRatio(theme.accentColor, theme.backgroundColor)).toBeGreaterThanOrEqual(3.2);
    });
  }
});
