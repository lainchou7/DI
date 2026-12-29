// DI 的全屏歌词舞台宿主页（D-086）。Folia 的 visualizer 原样渲染（AGPL-3.0，见 ../VENDORED.md），
// 这里只做三件事：接收 Swift 通过 window.__diStage.dispatch 推来的状态、用 Folia 自己的
// 解析器把原始歌词转成 LyricData、按 OBS 宿主（src/components/obs/ObsWebSourceApp.tsx）的
// 同一套流程驱动 VisualizerRenderer。
import React, { useEffect, useMemo, useRef, useState } from 'react';
import { createRoot } from 'react-dom/client';
import { useMotionValue } from 'framer-motion';
import VisualizerRenderer from '../src/components/visualizer/VisualizerRenderer';
import { NO_LYRIC_LINES } from '../src/utils/lyrics/noLyricLines';
import { findLatestActiveLineIndex } from '../src/utils/appPlaybackHelpers';
import { loadImagePixels } from '../src/utils/colorExtractor';
import { buildDICoverPalette } from './coverTheme';
import { coverBackground } from './coverBackground';
import { buildVisualizerTheme } from '../src/components/app/presentation/buildVisualizerTheme';
import { buildObsAppearanceFromShortcode } from '../src/utils/obsWebAppearance';
import { LyricParserFactory } from '../src/utils/lyrics/LyricParserFactory';
import { currentWebLyricTimeSec } from '../src/utils/webLyricSource';
import type { Line, LyricData, Theme } from '../src/types';
import type { RawLyricSource } from '../src/utils/lyrics/types';
import '../src/index.css';

// ---- 桥上的消息（Swift → JS），与 Sources/FoliaStage.swift 的 pushJSON 一一对应 ----

interface DITrackMsg {
  t: 'track';
  name: string;
  artist: string;
  album?: string | null;
  seed: string;
  cover: string | null; // data:image/... 或 null
}

interface DIClockMsg {
  t: 'clock';
  pos: number; // 锚点位置（秒）
  dur: number; // 全长（秒），未知为 0
  playing: boolean;
  at: number; // 锚点对应的 Date.now()
}

// raw 是 Folia 自己的 RawLyricSource（netease 原始 JSON 或 local 的 lrc 文本）；
// lines 是 DI 已解析的行（--stage-demo 的合成 sheet、或拿不到原文时的兜底）。
// key 是这首歌的标识：页面靠它认出「占位」和「真歌词」，不让占位把真词盖掉。
interface DILyricsMsg {
  t: 'lyrics';
  raw?: RawLyricSource;
  lines?: LineMsg[];
  wordTimed?: boolean;
  key?: string;
}

interface LineMsg {
  words?: { text: string; startTime: number; endTime: number }[];
  startTime: number;
  endTime: number;
  text: string;
  translation?: string | null;
}

interface DIModeMsg {
  t: 'mode';
  mode: string;
}

// Swift 侧的舞台状态（正在找歌词 / 来自哪里 / 没找到），显示在页面左下角。
interface DIStatusMsg {
  t: 'status';
  text: string;
}

interface DIClearMsg {
  t: 'clear';
}

interface DIAudioMsg {
  t: 'audio';
  power: number;
  bands: [number, number, number, number, number];
}

type DIMsg = DITrackMsg | DIClockMsg | DILyricsMsg | DIModeMsg | DIStatusMsg | DIClearMsg | DIAudioMsg;

interface DIClock {
  positionSec: number;
  durationSec: number;
  anchoredAtMs: number;
  playing: boolean;
}

const INITIAL_CLOCK: DIClock = { positionSec: 0, durationSec: 0, anchoredAtMs: 0, playing: false };

// ---- 歌词：原文交给 Folia 的解析器，兜底行手工映射 ----

function msgToLine(msg: LineMsg): import('../src/types').Line {
  const start = msg.startTime;
  // 占位行在 Swift 侧是 [0, ∞)：钳到一个大而有限的值，别把 1e308 喂给渲染层。
  const end = Math.min(Math.max(msg.endTime, start), start + 3600);
  const fullText = msg.text;
  let words = (msg.words ?? []).map((w) => ({ text: w.text, startTime: w.startTime, endTime: w.endTime }));
  if (words.length === 0) {
    // 没有逐字时间：把时长均分到字符上，效果接近逐行点亮。
    const chars = Array.from(fullText);
    const span = Math.max(0.001, (end - start) / Math.max(1, chars.length));
    words = chars.map((ch, i) => ({ text: ch, startTime: start + span * i, endTime: start + span * (i + 1) }));
  }
  return {
    words,
    startTime: start,
    endTime: end,
    fullText,
    translation: msg.translation ?? undefined,
  };
}

async function resolveLyrics(msg: DILyricsMsg): Promise<LyricData | null> {
  const log = (text: string) => {
    console.log('[di-stage]', text);
    window.webkit?.messageHandlers?.diLog?.postMessage(text);
  };
  if (msg.raw) {
    try {
      const parsed = await LyricParserFactory.parse(msg.raw);
      if (parsed) {
        log(`parsed ${parsed.lines.length} lines (word-by-word: ${parsed.isWordByWord === true})`);
        return parsed;
      }
      log('parser returned null');
    } catch (error) {
      log(`parse failed: ${String(error)}`);
    }
  }
  if (msg.lines && msg.lines.length > 0) {
    const lines = msg.lines.map(msgToLine);
    log(`using ${lines.length} mapped lines`);
    return { lines, isWordByWord: msg.wordTimed ?? lines.some((l) => (l.words?.length ?? 0) > 0) };
  }
  log('no lyrics in message');
  return null;
}
// ---- 宿主组件 ----

const FoliaStageHost: React.FC = () => {
  const [track, setTrack] = useState<DITrackMsg | null>(null);
  const [lyrics, setLyrics] = useState<LyricData | null>(null);
  const [statusText, setStatusText] = useState('');
  const [mode, setMode] = useState<string>(() => {
    const demo = new URLSearchParams(window.location.search).get('demo');
    return demo ? (new URLSearchParams(window.location.search).get('mode') || 'classic') : 'classic';
  });
  const clockRef = useRef<DIClock>(INITIAL_CLOCK);
  // duration 与 playing 进 state：时钟推送不重排画面，但这两样变了要重渲染。
  const [durationSec, setDurationSec] = useState(0);
  const [playing, setPlaying] = useState(false);
  const linesRef = useRef<Line[]>([]);
  linesRef.current = lyrics?.lines ?? [];
  const getTimeRef = useRef<(nowMs: number) => number>(() => 0);
  getTimeRef.current = (nowMs: number) => currentWebLyricTimeSec(clockRef.current, nowMs);

  const [currentLineIndex, setCurrentLineIndex] = useState(-1);
  const currentLineIndexRef = useRef(-1);
  const [palette, setPalette] = useState(() => buildDICoverPalette());
  // 当前歌词属于哪首歌，以及屏幕上是不是已经是真歌词（占位只有一行）。
  const lyricsKeyRef = useRef<string | null>(null);
  const hasRealLyricsRef = useRef(false);
  const trackKeyRef = useRef<string | null>(null);
  const lyricsGenerationRef = useRef(0);

  const currentTime = useMotionValue(0);
  const audioPower = useMotionValue(0);
  const bass = useMotionValue(0);
  const lowMid = useMotionValue(0);
  const mid = useMotionValue(0);
  const vocal = useMotionValue(0);
  const treble = useMotionValue(0);
  const spectrum = useMotionValue(new Uint8Array(0));
  const audioBands = useMemo(
    () => ({ bass, lowMid, mid, vocal, treble, spectrum }),
    [bass, lowMid, mid, spectrum, treble, vocal],
  );

  const resetTrackState = (nextTrack: DITrackMsg | null) => {
    lyricsGenerationRef.current += 1;
    trackKeyRef.current = nextTrack?.seed ?? null;
    setTrack(nextTrack);
    setLyrics(null);
    lyricsKeyRef.current = null;
    hasRealLyricsRef.current = false;
    currentLineIndexRef.current = -1;
    setCurrentLineIndex(-1);
    clockRef.current = INITIAL_CLOCK;
    currentTime.set(0);
    audioPower.set(0);
    bass.set(0);
    lowMid.set(0);
    mid.set(0);
    vocal.set(0);
    treble.set(0);
    setDurationSec(0);
    setPlaying(false);
  };

  // Swift → JS：window.__diStage.dispatch。页面挂好后向 Swift 报 ready，
  // Swift 会把当前完整快照重推一遍，所以这里不用处理早到的消息。
  useEffect(() => {
    // 页面里的任何崩溃都转发给 Swift 的日志，黑屏时好定位。
    window.addEventListener('error', (event) => {
      window.webkit?.messageHandlers?.diLog?.postMessage(
        `error: ${event.message} @ ${event.filename}:${event.lineno}`,
      );
    });
    window.addEventListener('unhandledrejection', (event) => {
      window.webkit?.messageHandlers?.diLog?.postMessage(`rejection: ${String(event.reason)}`);
    });
    (window as any).__diStage = {
      dispatch: (msg: DIMsg) => {
        try {
          switch (msg.t) {
            case 'track': {
              if (trackKeyRef.current !== msg.seed) resetTrackState(msg);
              else setTrack(msg);
              break;
            }
            case 'clear':
              resetTrackState(null);
              break;
            case 'audio': {
              const clamp = (value: number) => Math.max(0, Math.min(1, value));
              audioPower.set(clamp(msg.power));
              bass.set(clamp(msg.bands[0]));
              lowMid.set(clamp(msg.bands[1]));
              mid.set(clamp(msg.bands[2]));
              vocal.set(clamp(msg.bands[3]));
              treble.set(clamp(msg.bands[4]));
              break;
            }
            case 'clock':
              clockRef.current = {
                positionSec: msg.pos,
                durationSec: msg.dur,
                anchoredAtMs: msg.at,
                playing: msg.playing,
              };
              setDurationSec(msg.dur);
              setPlaying(msg.playing);
              break;
            case 'lyrics': {
              const generation = ++lyricsGenerationRef.current;
              const expectedKey = msg.key ?? trackKeyRef.current;
              void resolveLyrics(msg).then((data) => {
                if (generation !== lyricsGenerationRef.current || expectedKey !== trackKeyRef.current) return;
                if (data) {
                  setLyrics(data);
                  lyricsKeyRef.current = msg.key ?? null;
                  hasRealLyricsRef.current = data.lines.length > 1;
                } else if (msg.key === undefined) {
                  // 一条都没解析出来：清空（Swift 侧只会在真的没有歌词时这么推）。
                  setLyrics(null);
                }
                // 有 key 却是空/解析失败：留着屏幕上已有的歌词，别把画面清空。
              });
              break;
            }
            case 'mode':
              setMode(msg.mode);
              break;
            case 'status':
              setStatusText(msg.text);
              break;
          }
        } catch (error) {
          console.error('[di-stage] dispatch failed', error);
        }
      },
    };
    window.webkit?.messageHandlers?.diReady?.postMessage('ready');
    // 演示模式：不经 Swift，自己放一首假歌（--stage-demo 之外独立看画面用）。
    if (new URLSearchParams(window.location.search).get('demo')) startDemo(dispatch);
    return () => {
      delete (window as any).__diStage;
    };
  }, []);

  const dispatch = (msg: DIMsg) => (window as any).__diStage?.dispatch(msg);

  // DI 的配色跟随封面的整体占比；不随机补入封面之外的互补色。
  const coverUrl = track?.cover ?? null;
  useEffect(() => {
    let cancelled = false;
    if (!coverUrl) {
      setPalette(buildDICoverPalette());
      return () => {
        cancelled = true;
      };
    }
    void loadImagePixels(coverUrl)
      .then((pixels) => {
        if (!cancelled) setPalette(buildDICoverPalette(pixels));
      })
      .catch(() => {
        if (!cancelled) setPalette(buildDICoverPalette());
      });
    return () => {
      cancelled = true;
    };
  }, [coverUrl]);

  const theme: Theme = palette.theme;

  // 时钟与当前行：与 OBS 宿主同一个 rAF 循环。
  useEffect(() => {
    let frameId = 0;
    let lastBeat = 0;
    let reportedError = false;
    const tick = () => {
      // 循环必须活着：任何一帧里的异常都只记一次日志，不打断后续帧。
      try {
        const lyricTime = getTimeRef.current(Date.now());
        currentTime.set(lyricTime);
        const lines = linesRef.current;
        const next = lines.length > 0 ? findLatestActiveLineIndex(lines, lyricTime) : -1;
        if (next !== currentLineIndexRef.current) {
          currentLineIndexRef.current = next;
          setCurrentLineIndex(next);
        }
        // 心跳：每 3 秒把时间/行号写进诊断日志——「卡歌词」时能区分是时间停了、
        // 行号停了，还是渲染器没跟上。
        const now = Date.now();
        if (now - lastBeat > 3000) {
          lastBeat = now;
          const clock = clockRef.current;
          window.webkit?.messageHandlers?.diLog?.postMessage(
            `tick t=${lyricTime.toFixed(1)} line=${next}/${lines.length} playing=${clock.playing} pos=${clock.positionSec.toFixed(1)}`,
          );
        }
      } catch (error) {
        if (!reportedError) {
          reportedError = true;
          window.webkit?.messageHandlers?.diLog?.postMessage(`tick crashed: ${String(error)}`);
        }
      }
      frameId = window.requestAnimationFrame(tick);
    };
    frameId = window.requestAnimationFrame(tick);
    return () => window.cancelAnimationFrame(frameId);
  }, [currentTime]);

  const appearance = useMemo(
    () => buildObsAppearanceFromShortcode(null, { isDaylight: false, transparent: false, visualizerOverride: mode }),
    [mode],
  );
  const background = useMemo(
    () => coverBackground(appearance.background, palette.backgroundTheme),
    [appearance.background, palette.backgroundTheme],
  );

  const { visualizerTheme, visualizerSubtitleTheme } = buildVisualizerTheme({
    appStyle: {},
    theme,
    lyricsFontStyle: appearance.lyricsFontStyle ?? theme.fontStyle,
    lyricsFontWeight: appearance.lyricsFontWeight,
    lyricsCustomFontFamily: appearance.lyricsCustomFontFamily ?? null,
    lyricsFontFallbackFamilies: appearance.lyricsFontFallbackFamilies,
    subtitleFontInheritsLyrics: appearance.subtitleFontInheritsLyrics,
    subtitleFontStyle: appearance.subtitleFontStyle,
    subtitleFontWeight: appearance.subtitleFontWeight,
    subtitleFontFamily: appearance.subtitleFontFamily,
    subtitleFontFallbackFamilies: appearance.subtitleFontFallbackFamilies,
    visualizerMode: appearance.mode,
  });

  return (
    <div
      className="overflow-hidden"
      style={{ width: '100vw', height: '100vh', backgroundColor: theme.backgroundColor, color: theme.primaryColor }}
    >
      <VisualizerRenderer
        mode={appearance.mode}
        visualizerTunings={appearance.visualizerTunings}
        currentTime={currentTime}
        duration={durationSec}
        currentLineIndex={currentLineIndex}
        lines={lyrics?.lines ?? NO_LYRIC_LINES}
        theme={visualizerTheme}
        subtitleTheme={visualizerSubtitleTheme}
        isDaylight={false}
        audioPower={audioPower}
        audioBands={audioBands}
        songTitle={track?.name}
        songArtist={track?.artist}
        songAlbum={track?.album ?? null}
        coverUrl={coverUrl}
        showText={true}
        seed={track?.seed || 'di-stage'}
        paused={!playing}
        background={background}
        // The native playback capsule is outside the web tree, but still occupies
        // the bottom of the stage. Keep Folia's subtitle clearance even while the
        // controls fade out, so moving the pointer never makes translations jump.
        isPlayerChromeHidden={false}
      />
      {statusText ? (
        <div
          style={{
            position: 'fixed',
            left: 20,
            bottom: 18,
            color: 'rgba(255, 255, 255, 0.55)',
            fontSize: 13,
            fontFamily: 'ui-sans-serif, system-ui, -apple-system, "PingFang SC", sans-serif',
            textShadow: '0 1px 3px rgba(0, 0, 0, 0.6)',
            pointerEvents: 'none',
            userSelect: 'none',
          }}
        >
          {statusText}
        </div>
      ) : null}
    </div>
  );
};

// ---- 演示模式 ----

function startDemo(dispatch: (msg: DIMsg) => void) {
  const yrc = buildDemoYrc();
  dispatch({ t: 'mode', mode: new URLSearchParams(window.location.search).get('mode') || 'classic' });
  dispatch({
    t: 'track',
    name: '刘海里的小岛',
    artist: 'DI Stage Study',
    album: 'DI',
    seed: 'di-demo',
    cover: demoCover(),
  });
  dispatch({ t: 'lyrics', raw: { type: 'netease', yrc: { lyric: yrc }, lrc: { lyric: '' } } });
  const duration = 40;
  const restart = () =>
    dispatch({ t: 'clock', pos: 0, dur: duration, playing: true, at: Date.now() });
  restart();
  window.setInterval(restart, duration * 1000);
}

function buildDemoYrc(): string {
  const lines: [number, string, string][] = [
    [1.0, '刘海里住着一座小岛', 'A little island lives in the notch'],
    [6.0, '音乐一来它就长高', 'It grows taller when music plays'],
    [11.0, '六个波纹轻轻呼吸', 'Six ripples breathing softly'],
    [16.0, '把今晚唱给自己听', 'Singing tonight to itself'],
    [21.0, 'This is a latin line for the stage', ''],
    [26.0, '字母之间的空格 也要排得好看', ''],
    [31.0, '间奏过后 歌还会回来', ''],
    [36.0, '刘海合上 灯就熄了', ''],
  ];
  const per = 0.28;
  let out = '';
  let cursor = 0;
  for (const [start, text, translation] of lines) {
    let t = start;
    const parts: string[] = [];
    for (const ch of Array.from(text)) {
      const w = `(${t.toFixed(3)},${(t + per).toFixed(3)})${ch}`;
      parts.push(w);
      t += per;
    }
    out += `[${start.toFixed(3)}]${parts.join('')}`;
    if (translation) out += `\n[${start.toFixed(3)}]${translation}`;
    out += '\n';
    cursor = start;
  }
  void cursor;
  return out;
}

function demoCover(): string {
  const canvas = document.createElement('canvas');
  canvas.width = 300;
  canvas.height = 300;
  const ctx = canvas.getContext('2d');
  if (!ctx) return '';
  const gradient = ctx.createLinearGradient(0, 0, 300, 300);
  gradient.addColorStop(0, '#1b2a4a');
  gradient.addColorStop(0.5, '#274b8f');
  gradient.addColorStop(1, '#0d1220');
  ctx.fillStyle = gradient;
  ctx.fillRect(0, 0, 300, 300);
  ctx.fillStyle = 'rgba(240, 205, 120, 0.9)';
  ctx.beginPath();
  ctx.arc(150, 132, 58, 0, Math.PI * 2);
  ctx.fill();
  ctx.fillStyle = 'rgba(10, 14, 26, 0.92)';
  ctx.fillRect(0, 196, 300, 104);
  ctx.fillStyle = '#f0cd78';
  ctx.font = '600 34px ui-sans-serif, system-ui, sans-serif';
  ctx.fillText('DI', 128, 258);
  return canvas.toDataURL('image/png');
}

declare global {
  interface Window {
    webkit?: {
      messageHandlers: {
        diReady?: { postMessage: (message: unknown) => void };
        diLog?: { postMessage: (message: unknown) => void };
      };
    };
  }
}

const root = document.getElementById('root');
if (root) createRoot(root).render(<FoliaStageHost />);
