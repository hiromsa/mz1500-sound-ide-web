import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';
import { ChipBank } from '../../chips/ChipBank';
import { MmlCompiler } from '../../mml/MmlCompiler';
import { Z80Processor } from '../../z80/Z80Processor';
import { FmToneParameterCount } from '../MzsdSong';
import { Z80DriverImage } from '../Z80DriverImage';
import { Z80DriverMachine } from '../Z80DriverMachine';
import { SongBuilder } from './SongBuilder';

const Z80ClockHz = 3_579_545;

interface KeyOnEvent {
  runFrameIndex: number;
  tStateInFrame: number;
  kind: 'FM' | 'PSG1' | 'PSG2' | 'BEEP';
  channel: number;
}

interface TimingReport {
  framesRun: number;
  overrunFrames: number[];
  frameBusyTStates: number[];
  frameKeyOnEvents: Map<number, KeyOnEvent[]>;
}

/**
 * Z80DriverMachine にポート・メモリフックを差し込み、
 * 各 runFrame の処理時間 (T ステート)、オーバーラン発生フレーム、
 * および全チャンネルのキーオン時刻 (フレーム先頭からの T ステート) を計測する。
 */
function measureDriverTiming(musicData: Uint8Array, maxFrames: number, loop: boolean): TimingReport {
  const machine = new Z80DriverMachine(new ChipBank());
  machine.load(Z80DriverImage.defaultDriver, musicData, loop);

  const cpu = (machine as unknown as { processor: Z80Processor }).processor;
  const origPorts = cpu.portsSpace!;
  const origMem = cpu.memory!;

  const frameKeyOnEvents = new Map<number, KeyOnEvent[]>();
  const overrunFrames: number[] = [];
  const frameBusyTStates: number[] = [];
  let currentFrame = 0;
  let frameStartT = cpu.tStatesElapsedSinceReset;
  let lastMemT = frameStartT;
  let fmAddress = 0;
  const prevPsgVol = [new Uint8Array([15, 15, 15, 15]), new Uint8Array([15, 15, 15, 15])];
  let prevBeepGate = false;

  const recordKeyOn = (kind: KeyOnEvent['kind'], channel: number): void => {
    const tStateInFrame = cpu.tStatesElapsedSinceReset - frameStartT;
    let list = frameKeyOnEvents.get(currentFrame);
    if (!list) {
      list = [];
      frameKeyOnEvents.set(currentFrame, list);
    }
    list.push({ runFrameIndex: currentFrame, tStateInFrame, kind, channel });
  };

  cpu.portsSpace = {
    read: (port) => origPorts.read.call(origPorts, port),
    write: (port, value) => {
      const lowPort = port & 0xff;
      if (port === 0x0708) {
        fmAddress = value;
      } else if (port === 0x0709) {
        if (fmAddress === 0x08 && (value & 0x78) !== 0) {
          recordKeyOn('FM', value & 0x07);
        }
      } else if (lowPort === 0xf2 || lowPort === 0xf3) {
        const chipIdx = lowPort === 0xf2 ? 0 : 1;
        if ((value & 0x90) === 0x90) {
          const ch = (value >>> 5) & 0x03;
          const vol = value & 0x0f;
          if (vol < 0x0f && prevPsgVol[chipIdx][ch] === 0x0f) {
            recordKeyOn(chipIdx === 0 ? 'PSG1' : 'PSG2', ch);
          }
          prevPsgVol[chipIdx][ch] = vol;
        }
      }
      origPorts.write.call(origPorts, port, value);
    },
  };

  cpu.memory = {
    read: (address) => {
      if (!machine.isHalted) {
        lastMemT = cpu.tStatesElapsedSinceReset;
      }
      return origMem.read.call(origMem, address);
    },
    write: (address, value) => {
      if (address === 0xe008) {
        const gateOn = (value & 0x01) !== 0;
        if (gateOn && !prevBeepGate) {
          recordKeyOn('BEEP', 0);
        }
        prevBeepGate = gateOn;
      }
      origMem.write.call(origMem, address, value);
    },
  };

  for (let frame = 0; frame < maxFrames && !machine.isFinished; frame++) {
    currentFrame = frame;
    frameStartT = cpu.tStatesElapsedSinceReset;
    lastMemT = frameStartT;
    machine.runFrame();
    const busyT = machine.isHalted ? lastMemT - frameStartT : Z80DriverMachine.FrameTStates;
    frameBusyTStates.push(busyT);
    if (!machine.isHalted) {
      overrunFrames.push(frame);
    }
  }

  return {
    framesRun: frameBusyTStates.length,
    overrunFrames,
    frameBusyTStates,
    frameKeyOnEvents,
  };
}

function buildTestFmTone(): Uint8Array {
  const tone = new Uint8Array(FmToneParameterCount);
  tone[0] = 4; // ALG
  tone[1] = 3; // FB
  for (let op = 0; op < 4; op++) {
    const o = 2 + op * 11;
    tone[o + 0] = 31; // AR
    tone[o + 1] = 10; // D1R
    tone[o + 2] = 0; // D2R
    tone[o + 3] = 7; // RR
    tone[o + 4] = 2; // D1L
    tone[o + 5] = op === 3 ? 0 : 25; // TL
    tone[o + 6] = 0; // KS
    tone[o + 7] = 1; // MUL
    tone[o + 8] = 0; // DT1
    tone[o + 9] = 0; // DT2
    tone[o + 10] = 0; // AMS
  }
  return tone;
}

describe('Z80Driver タイミング検証 (同時発音・ジッタ・フレーム内完結)', () => {
  it('17ch 同時キーオンの発音ズレが 0.5ms 未満に抑えられる (ダブルバッファ Stage B 一斉出力)', () => {
    const builder = new SongBuilder();
    builder.addFmTone(buildTestFmTone());

    for (let ch = 0; ch < 17; ch++) {
      const cmds = [SongBuilder.rest(8)];
      if (ch >= 9) {
        cmds.push(SongBuilder.tone(0));
      }
      cmds.push(SongBuilder.note(60 + (ch % 12), 16, 12));
      cmds.push(SongBuilder.trackEnd());
      builder.addTrack(ch, ...cmds);
    }

    const report = measureDriverTiming(builder.build(), 30, false);
    const konFrames = [...report.frameKeyOnEvents.entries()].filter(([, ev]) => ev.length === 17);
    expect(konFrames.length).toBeGreaterThanOrEqual(1);

    const [, events] = konFrames[0];
    const ts = events.map((e) => e.tStateInFrame);
    const skewMs = ((Math.max(...ts) - Math.min(...ts)) * 1000) / Z80ClockHz;
    expect(skewMs).toBeLessThan(0.5);
  });

  it('17ch 重負荷演奏 (FM + @VE + @EP + PAN + VOL) の全17ch発音ズレが 0.5ms 未満に抑えられる', () => {
    const builder = new SongBuilder();
    builder.addFmTone(buildTestFmTone());
    builder.addVolumeEnvelope([15, 14, 12, 10, 8], 1);
    builder.addPitchEnvelope([0, 4, 8, 4, 0], 1);

    for (let ch = 0; ch < 17; ch++) {
      const cmds = [SongBuilder.rest(8)];
      if (ch < 6) {
        cmds.push(SongBuilder.venv(0));
        cmds.push(SongBuilder.penv(0));
        cmds.push(SongBuilder.volume(14));
      } else if (ch >= 9) {
        cmds.push(SongBuilder.tone(0));
        cmds.push(SongBuilder.pan(3));
        cmds.push(SongBuilder.volume(14));
        cmds.push(SongBuilder.penv(0));
      }
      cmds.push(SongBuilder.note(48 + (ch % 12), 16, 12));
      cmds.push(SongBuilder.note(52 + (ch % 12), 16, 12));
      cmds.push(SongBuilder.trackEnd());
      builder.addTrack(ch, ...cmds);
    }

    const report = measureDriverTiming(builder.build(), 48, false);
    const konFrames = [...report.frameKeyOnEvents.entries()].filter(([, ev]) => ev.length === 17);
    expect(konFrames.length).toBeGreaterThanOrEqual(2);

    for (const [, events] of konFrames) {
      const ts = events.map((e) => e.tStateInFrame);
      const skewMs = ((Math.max(...ts) - Math.min(...ts)) * 1000) / Z80ClockHz;
      expect(skewMs).toBeLessThan(0.5);
    }
  });

  it('軽負荷フレーム (1ch) と重負荷フレーム (FM 8ch @1 切替) がいずれもフレーム内完結し定常ノート発音ジッタが極小', () => {
    const builder = new SongBuilder();
    builder.addFmTone(buildTestFmTone());
    builder.addFmTone(buildTestFmTone());

    builder.addTrack(
      9,
      SongBuilder.tone(0),
      SongBuilder.note(60, 16, 14),
      SongBuilder.tone(1),
      SongBuilder.note(64, 16, 14),
      SongBuilder.note(67, 16, 14),
      SongBuilder.trackEnd(),
    );
    for (let ch = 10; ch <= 16; ch++) {
      builder.addTrack(
        ch,
        SongBuilder.rest(16),
        SongBuilder.tone(1),
        SongBuilder.note(60 + ch - 10, 16, 14),
        SongBuilder.note(64 + ch - 10, 16, 14),
        SongBuilder.trackEnd(),
      );
    }

    const report = measureDriverTiming(builder.build(), 52, false);
    const konFrames = [...report.frameKeyOnEvents.entries()];
    const lightEntry = konFrames.find(([, ev]) => ev.length === 1);
    const patchLoadEntry = konFrames.filter(([, ev]) => ev.length === 8)[0];
    const steady8chEntry = konFrames.filter(([, ev]) => ev.length === 8)[1];

    expect(lightEntry).toBeDefined();
    expect(patchLoadEntry).toBeDefined();
    expect(steady8chEntry).toBeDefined();

    const lightT = Math.min(...lightEntry![1].map((e) => e.tStateInFrame));
    const loadFirstT = Math.min(...patchLoadEntry![1].map((e) => e.tStateInFrame));
    const loadLastT = Math.max(...patchLoadEntry![1].map((e) => e.tStateInFrame));
    const steadyFirstT = Math.min(...steady8chEntry![1].map((e) => e.tStateInFrame));

    const steadyJitterMs = (Math.abs(steadyFirstT - lightT) * 1000) / Z80ClockHz;
    const loadSkewMs = ((loadLastT - loadFirstT) * 1000) / Z80ClockHz;

    expect(report.overrunFrames).toEqual([]);
    expect(steadyJitterMs).toBeLessThan(1.0);
    expect(loadSkewMs).toBeLessThan(0.5);
  });

  it('サンプル曲 04_bgm_loop_fm_opm.mml が初回立上り以降フレームオーバーランなしで同時発音 0.5ms 未満', () => {
    const mmlPath = resolve(process.cwd(), 'samples/03_by_purpose/04_bgm_loop_fm_opm.mml');
    const mml = readFileSync(mmlPath, 'utf-8');
    const compiled = new MmlCompiler().compile(mml);
    expect(compiled.success, compiled.diagnostics.map((d) => String(d)).join('\n')).toBe(true);
    expect(compiled.musicData).not.toBeNull();

    const report = measureDriverTiming(compiled.musicData as Uint8Array, 600, true);
    const playbackOverruns = report.overrunFrames.filter((f) => f >= 2);
    let maxSkewT = 0;
    for (const [, events] of report.frameKeyOnEvents) {
      if (events.length >= 2) {
        const ts = events.map((e) => e.tStateInFrame);
        const spread = Math.max(...ts) - Math.min(...ts);
        if (spread > maxSkewT) {
          maxSkewT = spread;
        }
      }
    }
    const maxSkewMs = (maxSkewT * 1000) / Z80ClockHz;

    expect(playbackOverruns).toEqual([]);
    expect(maxSkewMs).toBeLessThan(0.5);
  });
});
