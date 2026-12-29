import React from 'react';
import { DEFAULT_LATENT_BACKGROUND_TUNING, type Theme } from '../src/types';
import type { VisualizerBackgroundConfig } from '../src/components/visualizer/backgrounds/definition';
import { appendVisualizerBackgroundEntry } from '../src/components/visualizer/backgrounds/registry';
import LatentBackground from '../src/components/visualizer/backgrounds/latent/LatentBackground';

interface DICoverBackgroundConfig extends VisualizerBackgroundConfig {
  diCoverTheme: Theme;
}

// Use Folia's renderer through its extension point; leave every vendored file intact.
appendVisualizerBackgroundEntry({
  mode: 'di-cover', order: 36, labelKey: 'di.cover', labelFallback: '封面配色',
  render: props => (
    <LatentBackground
      {...props}
      theme={(props.config as DICoverBackgroundConfig | undefined)?.diCoverTheme ?? props.theme}
      // The host already read the cover and weighted its palette. Reading it again
      // here would give a 2% accent the same mesh slot as a 90% dominant colour.
      coverUrl={null}
      tuning={DEFAULT_LATENT_BACKGROUND_TUNING}
      blendMs={Math.max(800, props.blendMs ?? 0)}
    />
  ),
});

export const coverBackground = (
  config: VisualizerBackgroundConfig, theme: Theme,
): DICoverBackgroundConfig => ({ ...config, mode: 'di-cover', diCoverTheme: theme });
