/**
 * DcsgChip (SN76489AN 相当) のテスト。
 * (移植元: tests/MzSound.Player.Tests/MzsdSequencerTests.cs の DcsgChipTests +
 * tools/cs-probe による C# 版との標本一致検証)
 */
import { describe, expect, it } from 'vitest';
import { loadReference } from './referenceLoader';
import { DcsgChip } from '../DcsgChip';

describe('DcsgChip', () => {
  // (C# DcsgChipTests.SetTonePeriod_ComputesFrequency)
  it('setTonePeriod computes frequency', () => {
    const chip = new DcsgChip();
    chip.setTonePeriod(0, 253);

    expect(chip.toneFrequency(0)).toBeCloseTo(DcsgChip.ClockHz / 32.0 / 254.0, 3);
  });

  // (C# DcsgChipTests.Attenuation15_IsSilent)
  it('attenuation 15 is silent', () => {
    const chip = new DcsgChip();
    chip.setTonePeriod(0, 253);
    chip.setAttenuation(0, 15);

    expect(chip.channelLevel(0)).toBe(0);
  });

  // (C# DcsgChipTests.NoiseControl_StoresMode)
  it('noise control stores mode', () => {
    const chip = new DcsgChip();
    chip.setNoiseControl(true, 2);

    expect(chip.noiseClock).toBeCloseTo(DcsgChip.ClockHz / 2048.0, 3);
  });

  it('clamps registers to valid ranges', () => {
    const chip = new DcsgChip();
    chip.setTonePeriod(0, -5);
    expect(chip.tonePeriodRegister(0)).toBe(0);
    chip.setTonePeriod(0, 2000);
    expect(chip.tonePeriodRegister(0)).toBe(1023);

    chip.setAttenuation(1, -1);
    expect(chip.attenuationRegister(1)).toBe(0);
    chip.setAttenuation(1, 16);
    expect(chip.attenuationRegister(1)).toBe(15);

    chip.setNoiseControl(false, 9);
    expect(chip.isNoiseWhite).toBe(false);
    expect(chip.noiseRateMode).toBe(3);

    chip.setChannelGain(0, 2.5);
    expect(chip.channelLevel(0)).toBe(1); // attenuation 0 / gain 1 (クランプ) → 最大レベル 1
  });

  // 仮想キーボードの鍵盤有効判定 / 発音周波数量子化で使用するレジスタ変換。
  // A4 = 440Hz → period = round(3579545 / 32 / 440) - 1 = 253
  it('tonePeriodForFrequency quantizes frequencies to the 10-bit register', () => {
    expect(DcsgChip.tonePeriodForFrequency(440.0)).toBe(253);
    // レジスタ上限を超える低音は最低周期 (period 1023) に丸められる (= 実機で鳴る最低音)
    expect(DcsgChip.tonePeriodForFrequency(20.0)).toBe(1023);
    expect(DcsgChip.toneFrequencyForPeriod(1023)).toBeCloseTo(DcsgChip.ClockHz / 32.0 / 1024.0, 3);
    // 上限方向のクランプ (period 0 = 最高周波数)
    expect(DcsgChip.tonePeriodForFrequency(1000000.0)).toBe(0);
    expect(DcsgChip.toneFrequencyForPeriod(0)).toBeCloseTo(DcsgChip.ClockHz / 32.0, 3);
  });

  // LowestMidiNote = 実機 10bit period レジスタで発音できる最低 MIDI ノート。
  // 仮想キーボードの鍵盤無効化 (PSG 選択時 A0〜G#2) と発音ガードの根拠
  it('LowestMidiNote is the lowest note the 10-bit period register can play', () => {
    const noteToFrequency = (note: number): number => 440.0 * 2 ** ((note - 69) / 12.0);
    // A2 (MIDI 45) はレジスタ内に収まる
    expect(DcsgChip.LowestMidiNote).toBe(45);
    expect(
      DcsgChip.tonePeriodForFrequency(noteToFrequency(DcsgChip.LowestMidiNote)),
    ).toBeLessThanOrEqual(DcsgChip.MaxTonePeriod);
    // 1 つ下の G#2 (MIDI 44) はレジスタ上限を超えるため発音不可 (= 最低音へ丸められる)
    expect(
      DcsgChip.tonePeriodForFrequency(noteToFrequency(DcsgChip.LowestMidiNote - 1)),
    ).toBe(DcsgChip.MaxTonePeriod);
  });

  it('noise clock follows tone 2 in mode 3', () => {
    const chip = new DcsgChip();
    chip.setTonePeriod(2, 253);
    chip.setNoiseControl(true, 3);

    expect(chip.noiseClock).toBeCloseTo(chip.toneFrequency(2), 3);
  });

  it('computes @IN integrated period for 15x tone2 frequency', () => {
    const period = DcsgChip.noiseIntegratePeriodForFrequency(110.0);
    expect(period).toBe(67);
    const chip = new DcsgChip();
    chip.setTonePeriod(2, period);
    chip.setNoiseControl(false, 3);
    expect(chip.noiseClock / 15.0).toBeCloseTo(110.0, 0);
  });

  it('renders silence while the UI channel gain is muted', () => {
    const chip = new DcsgChip();
    chip.setTonePeriod(0, 253);
    chip.setAttenuation(0, 0);
    chip.setAttenuation(1, 15);
    chip.setAttenuation(2, 15);
    chip.setAttenuation(3, 15);

    // 既定は鳴る状態 (BEEP / FM と同じ初期ゲイン)
    expect(chip.channelLevel(0)).toBeGreaterThan(0);
    expect(chip.renderSample(48000.0)).not.toBe(0);

    // チャンネルゲイン 0 (プレビューミュート) で VU / 実音ともに無音
    chip.setChannelGain(0, 0);
    expect(chip.channelLevel(0)).toBe(0);
    expect(chip.renderSample(48000.0)).toBe(0);
  });

  it('renders silence when the noise channel gain is muted', () => {
    const chip = new DcsgChip();
    chip.setAttenuation(0, 15);
    chip.setAttenuation(1, 15);
    chip.setAttenuation(2, 15);
    chip.setNoiseControl(true, 0);

    expect(chip.renderSample(48000.0)).not.toBe(0);

    chip.setChannelGain(3, 0);
    expect(chip.channelLevel(3)).toBe(0);
    expect(chip.renderSample(48000.0)).toBe(0);
  });

  it('renders the same tone samples as the C# reference', () => {
    const chip = new DcsgChip();
    chip.setTonePeriod(0, 253);
    chip.setAttenuation(0, 0);
    chip.setAttenuation(1, 15);
    chip.setAttenuation(2, 15);
    chip.setAttenuation(3, 15);

    const samples = Array.from({ length: 200 }, () => chip.renderSample(48000.0));
    expect(samples).toEqual(loadReference().dcsgSamples);
  });

  // C# オリジナルの LFSR は AND フィードバック実装のため、白噪開始から数標本で
  // LFSR が 0x0000 (bit0 固定) に落ちて DC 出力 (-0.25 定常) となり無音化する
  // (reference.json の dcsgNoiseSamples が全標本 -0.25 固定であることが証拠)。
  // 本移植は実機準拠の XOR フィードバック (bit0 ^ bit3) へ修正したため、
  // C# 標本との一致検証は意図的な差分としてスキップする (web_core_port.md §3.1)。
  it.skip('renders the same noise samples as the C# reference (intentional difference: LFSR XOR feedback)', () => {
    const chip = new DcsgChip();
    chip.setAttenuation(0, 15);
    chip.setAttenuation(1, 15);
    chip.setAttenuation(2, 15);
    chip.setNoiseControl(true, 0);

    const samples = Array.from({ length: 100 }, () => chip.renderSample(48000.0));
    expect(samples).toEqual(loadReference().dcsgNoiseSamples);
  });

  it('keeps the white noise LFSR running without the zero attractor', () => {
    // XOR フィードバック (bit0 ^ bit3) では LFSR が 0x0000 に落ちないため、
    // 白噪は長時間にわたり正負が変動する出力を保つ (実機準拠)
    const chip = new DcsgChip();
    chip.setAttenuation(0, 15);
    chip.setAttenuation(1, 15);
    chip.setAttenuation(2, 15);
    chip.setNoiseControl(true, 0);

    let min = Infinity;
    let max = -Infinity;
    for (let i = 0; i < 48000; i++) {
      const sample = chip.renderSample(48000.0); // 1 秒分
      if (sample < min) min = sample;
      if (sample > max) max = sample;
    }

    expect(max).toBeGreaterThan(0.2);
    expect(min).toBeLessThan(-0.2);
  });

  it('keeps the periodic noise running through the feedback bit', () => {
    // 周期ノイズ (bit0 パススルー) も 15bit 循環で鳴り続ける
    const chip = new DcsgChip();
    chip.setAttenuation(0, 15);
    chip.setAttenuation(1, 15);
    chip.setAttenuation(2, 15);
    chip.setNoiseControl(false, 2);

    let min = Infinity;
    let max = -Infinity;
    for (let i = 0; i < 48000; i++) {
      const sample = chip.renderSample(48000.0); // 1 秒分
      if (sample < min) min = sample;
      if (sample > max) max = sample;
    }

    expect(max).toBeGreaterThan(0.2);
    expect(min).toBeLessThan(-0.2);
  });

  it('runs the white noise LFSR at a maximal 15-bit cycle length (32767)', () => {
    // 実機 TI SN76489AN は 15bit シフトレジスタ (bit14 挿入、white = bit0 ^ bit1)。
    const chip = new DcsgChip();
    chip.setNoiseControl(true, 2);

    const first = chip.lfsrState;
    let steps = 0;
    do {
      chip.advanceLfsrForTest();
      steps++;
    } while (chip.lfsrState !== first && steps <= 70000);

    expect(steps).toBe(32767);
  });

  it('cycles the periodic noise in 15 steps (15-bit register)', () => {
    // 周期ノイズ (bit0 パススルー) は 15bit 循環で 15 ステップ周期 (実機準拠)
    const chip = new DcsgChip();
    chip.setNoiseControl(false, 2);

    const first = chip.lfsrState;
    let steps = 0;
    do {
      chip.advanceLfsrForTest();
      steps++;
    } while (chip.lfsrState !== first && steps <= 70000);

    expect(steps).toBe(15);
  });

  it('attenuates the alias high band of the noise output', () => {
    // シフトクロック (55.9〜223.7kHz) は音声ナイキスト (24kHz) を大きく超えるため、
    // そのまま出力すると標本化エイリアスが金属的な高音として聞こえる。
    // 出力段のローパス (8kHz 2 段) により隣接標本差 (高周波エネルギーの代理) を抑制する。
    // (フィルタ無しの白噪 ±1 ランダム列では隣接差の平均が約 1.0 になる)
    const chip = new DcsgChip();
    chip.setAttenuation(0, 15);
    chip.setAttenuation(1, 15);
    chip.setAttenuation(2, 15);
    chip.setNoiseControl(true, 0); // 最悪ケース: 223.7kHz

    let diffSum = 0;
    let prev = chip.renderSample(48000.0);
    for (let i = 0; i < 48000; i++) {
      const sample = chip.renderSample(48000.0);
      diffSum += Math.abs(sample - prev);
      prev = sample;
    }

    expect(diffSum / 48000).toBeLessThan(0.3);
  });

  it('blocks the DC component of the periodic noise', () => {
    // 周期ノイズ (bit0 循環) は初期位相により大きな DC 成分を持つため、
    // 出力コンデンサ相当の DC ブロックで平均値を 0 に保つ
    const chip = new DcsgChip();
    chip.setAttenuation(0, 15);
    chip.setAttenuation(1, 15);
    chip.setAttenuation(2, 15);
    chip.setNoiseControl(false, 2);

    let sum = 0;
    for (let i = 0; i < 48000; i++) {
      sum += chip.renderSample(48000.0);
    }

    expect(Math.abs(sum / 48000)).toBeLessThan(0.05);
  });

  it('maps note names to the 3-stage noise rate (octave independent)', () => {
    // 音名ベースの分周ヒント (c〜d# = 2 低 / e〜f# = 1 中 / g〜b = 0 高、オクターブ不問)
    expect(DcsgChip.noiseRateForNote(60)).toBe(2); // c4
    expect(DcsgChip.noiseRateForNote(61)).toBe(2); // c#4
    expect(DcsgChip.noiseRateForNote(63)).toBe(2); // d#4
    expect(DcsgChip.noiseRateForNote(64)).toBe(1); // e4
    expect(DcsgChip.noiseRateForNote(66)).toBe(1); // f#4
    expect(DcsgChip.noiseRateForNote(67)).toBe(0); // g4
    expect(DcsgChip.noiseRateForNote(69)).toBe(0); // a4
    expect(DcsgChip.noiseRateForNote(71)).toBe(0); // b4
    expect(DcsgChip.noiseRateForNote(72)).toBe(2); // c5 (オクターブ不問)
    expect(DcsgChip.noiseRateForNote(-1)).toBe(DcsgChip.noiseRateForNote(255)); // 8bit ラップ規約
  });

  it('renders the 3-stage white noise with rate-dependent brightness', () => {
    // 分周レートが下がるほど出力 LPF (8k → 4k → 2kHz) で沈んだ音になる。
    // 高域エネルギーの代理として隣接標本差の平均を比較する。
    const diffAverage = (rate: number): number => {
      const chip = new DcsgChip();
      chip.setAttenuation(0, 15);
      chip.setAttenuation(1, 15);
      chip.setAttenuation(2, 15);
      chip.setNoiseControl(true, rate);

      let prev = chip.renderSample(48000.0);
      let diffSum = 0;
      for (let i = 0; i < 48000; i++) {
        const sample = chip.renderSample(48000.0);
        diffSum += Math.abs(sample - prev);
        prev = sample;
      }
      return diffSum / 48000;
    };

    const low = diffAverage(2);
    const mid = diffAverage(1);
    const high = diffAverage(0);
    expect(low).toBeGreaterThan(0.004); // 沈んでも無音にはならない
    expect(low).toBeLessThan(mid);
    expect(mid).toBeLessThan(high);
  });
});
