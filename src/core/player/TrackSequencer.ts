/**
 * 1 トラック分の演奏状態機械。MZSD 命令列を解釈し、DCSG / BEEP / FM へレジスタ書き込みを行う。
 * 時間はすべてフレーム (1/60 秒) 基準。呼び出し側 (MzsdSequencer) が 60Hz で tick を呼ぶ。
 * (移植元: MzSound.Player/Sequencer/TrackSequencer.cs)
 */
import { BeepChip } from '../chips/BeepChip';
import { ChipBank } from '../chips/ChipBank';
import { DcsgChip } from '../chips/DcsgChip';
import { FM_OP_REGISTER_SLOTS, fmKcKfForPitch, FM_PITCH_UNIT, writeFmToneRegisters } from './FmToneRegisters';
import type { FmToneDef, MzsdSong } from './MzsdSong';
import { MzsdOp, readInt16, readUInt16 } from './MzsdSong';

/** DCSG チャンネル割り当て (チップ + チャンネル番号)。 */
interface DcsgAssignment {
  readonly chip: DcsgChip;

  readonly channel: number;
}

export class TrackSequencer {
  private static readonly maxLoopDepth = 8;

  /** トラック番号 → DCSG チャンネル対応 (0-2 = tone、3 = noise)。 */
  private static resolveDcsg(trackIndex: number, chips: ChipBank): DcsgAssignment | null {
    if (trackIndex <= 3) {
      return { chip: chips.psg1, channel: trackIndex }; // P1-P3 + N1
    }

    if (trackIndex <= 7) {
      return { chip: chips.psg2, channel: trackIndex - 4 }; // P4-P6 + N2
    }

    return null;
  }

  private readonly song: MzsdSong;

  private readonly chips: ChipBank;

  private readonly trackIndexValue: number;

  private readonly dcsg: DcsgAssignment | null;

  private readonly isBeep: boolean;

  private readonly isFm: boolean;

  private readonly isNoise: boolean;

  /** DCSG トーン 3 トラック (P3 / P6)。@IN ノイズ統合モードの対象。 */
  private readonly isDcsgTone3: boolean;

  private readonly fmChannel: number;

  private readonly loopPositions = new Array<number>(TrackSequencer.maxLoopDepth).fill(0);

  private readonly loopRemaining = new Array<number>(TrackSequencer.maxLoopDepth).fill(0);

  private loopDepth = 0;

  private pointer = 0;

  private lenRemaining = 0;

  private gateRemaining = 0;

  private noteOn = false;

  private ended = false;

  private volume = 15; // MML 音量 (0-15、15 = 最大)

  private attenuation = 0; // レジスタ減衰量 = 15 - 音量 (エンベロープ適用時はその値)

  /** FM 専用音量 (@v コマンド、0-127、127 = 最大)。fineVolume 有効時のみ参照。 */
  private fmVolume = 127;

  /** true = @v (0-127) モード (TL = 127 - fmVolume) / false = v モード (TL = attenuation × 8)。 */
  private fineVolume = false;

  private transpose = 0;

  private detune = 0;

  private sweep = 0;

  /** ノイズ波形 (0 = periodic / 1 = white)。N1 / N2 トラックのみ参照 (@WN)。 */
  private noiseWhite = 1;

  /**
   * ノイズ統合モード (0 = 解除 / 1 = periodic 連動 / 2 = white 連動)。
   * P3 / P6 トラックのみ参照 (@IN)。統合中はノイズチャンネルが tone2 の周波数レジスタ
   * (このトラックの音符音程) で駆動され、発音もノイズチャンネルへ切り替わる。
   */
  private noiseIntegrate = 0;

  private venvIndex = -1;

  private venvPos = 0;

  private venvReleasing = false;

  private penvIndex = -1;

  private penvPos = 0;

  private penvValue = 0;

  private basePeriod = 0; // P トラック: ノートから計算した DCSG period

  private baseCounter = 0; // B トラック: ノートから計算した 8253 counter

  private basePitch = 0; // F トラック: ノートから計算したピッチ内部値 (1 semitone = 64)

  private sweepElapsed = 0;

  private fmToneIndex = -1;

  /** ステレオ定位 (p コマンド)。0: 無出力 / 1: 左 / 2: 右 / 3: 左右 (初期値)。 */
  private pan = 3;

  /** 現在の ALG/FB (pan 変更時の 0x20 レジスタ再合成用)。 */
  private fmAlgFb = 0;

  /** 音色適用時に保存した OP ごとの TL (音量オフセット合成の基準)。音色未指定時は全 0。 */
  private readonly fmToneLevels = [0, 0, 0, 0];

  /** 非連動ノイズの分周ヒント (直近の音符の音名から算出)。 */
  private noiseRateHint = 0;

  /** 直近ノート開始時の MIDI ノート番号 (transpose 適用済み, 0-127)。 */
  private currentMidiNoteValue = 60;

  /** ノート開始 (startNote) ごとに単調増加する識別カウンタ。 */
  private noteAttackCount = 0;

  constructor(song: MzsdSong, trackIndex: number, chips: ChipBank) {
    this.song = song;
    this.chips = chips;
    this.trackIndexValue = trackIndex;
    this.dcsg = TrackSequencer.resolveDcsg(trackIndex, chips);
    this.isBeep = trackIndex === 8;
    this.isFm = trackIndex >= 9;
    this.isNoise = trackIndex === 3 || trackIndex === 7;
    this.isDcsgTone3 = trackIndex === 2 || trackIndex === 6;
    this.fmChannel = trackIndex - 9;
  }

  get trackIndex(): number {
    return this.trackIndexValue;
  }

  /** 現在のデータポインタ (演奏位置ハイライト用)。 */
  get currentOffset(): number {
    return this.pointer;
  }

  get isEnded(): boolean {
    return this.ended;
  }

  /** 現在発音中 (キーオン) かどうか。 */
  get isNoteOn(): boolean {
    return this.noteOn;
  }

  /** 直近ノート開始時の MIDI ノート番号 (transpose 適用済み, 0-127)。 */
  get currentMidiNote(): number {
    return this.currentMidiNoteValue;
  }

  /** ノート開始ごとに単調増加するシーケンス番号 (連続同音トリガ識別用)。 */
  get attackSequence(): number {
    return this.noteAttackCount;
  }

  /** 現在のトラック正規化音量 (0.0-1.0)。 */
  get normalizedLevel(): number {
    if (this.isBeep) {
      return this.attenuation < 15 ? 1 : 0;
    }
    if (this.isFm && this.fineVolume) {
      return Math.min(Math.max(this.fmVolume / 127, 0), 1);
    }
    return Math.min(Math.max((15 - this.attenuation) / 15, 0), 1);
  }

  /** 演奏を開始オフセットへ戻す (L ループ復帰 / 先頭リセット)。 */
  reset(startOffset: number): void {
    this.pointer = startOffset;
    this.lenRemaining = 0;
    this.gateRemaining = 0;
    this.noteOn = false;
    this.loopDepth = 0;
    this.sweepElapsed = 0;
    this.venvReleasing = false;
    this.ended = startOffset <= 0;
    this.keyOff();
  }

  /** 1 フレーム分進める。 */
  tick(): void {
    if (this.ended) {
      return;
    }

    // ゲート処理をイベント実行より先に行う (ノート開始フレーム自体を 1 発音フレームとして数える。
    // gate == len のときキーオフと次ノート開始が同フレームになり、音符境界に無音フレームが入らない)
    if (this.noteOn && this.gateRemaining > 0) {
      this.gateRemaining--;
      if (this.gateRemaining === 0) {
        this.keyOff();
      }
    }

    // 残り時間が無ければ、次の NOTE/REST に到達するまで制御命令を実行する
    if (this.lenRemaining <= 0) {
      while (this.lenRemaining <= 0 && !this.ended) {
        this.executeNext();
      }

      if (this.ended) {
        return;
      }
    }

    this.lenRemaining--;

    this.applyVolumeFrame();
    this.applyPitchEnvFrame();
    this.applyPitchFrame();
  }

  /** ノート番号 (セミトーン絶対値、A4=69) → 周波数。 */
  private static noteFrequency(note: number): number {
    const clamped = Math.min(Math.max(note, 0), 127);
    return 440.0 * Math.pow(2.0, (clamped - 69) / 12.0);
  }

  /** 周波数 → DCSG トーン period (0-1023)。 */
  private periodFor(frequency: number): number {
    const period = Math.round(DcsgChip.ClockHz / 32.0 / Math.max(1.0, frequency)) - 1;
    return Math.min(Math.max(period, 0), 1023);
  }

  private executeNext(): void {
    const data = this.song.data;
    const op = data[this.pointer++];

    switch (op) {
      case MzsdOp.Note: {
        const note = data[this.pointer++];
        const len = readUInt16(data, this.pointer);
        this.pointer += 2;
        const gate = readUInt16(data, this.pointer);
        this.pointer += 2;
        this.lenRemaining = Math.max(1, len);
        this.gateRemaining = Math.min(Math.max(gate, 0), len);
        this.startNote(note);
        break;
      }

      case MzsdOp.Rest: {
        const len = readUInt16(data, this.pointer);
        this.pointer += 2;
        this.lenRemaining = Math.max(1, len);
        // ノート発音中のみキーオフする。
        // 既にキーオフ済み (ゲート終端後 / 連続休符 / 曲先頭の休符) で休符が
        // キーオフすると @VE のリリース区間が再始動し、休符なのにリリース音が
        // 鳴ってしまうため (C# KeyOff 準拠からの意図的差分・web_core_port.md §3.1)。
        // gateRemaining > 0 は asm 側 (CH_GATE != 0) と同一の発音中判定。
        if (this.noteOn && this.gateRemaining > 0) {
          this.keyOff();
        }
        break;
      }

      case MzsdOp.Tempo:
        // 時間はすべてフレーム数で格納済みのため演奏への影響なし (実機ドライバとの互換用)
        this.pointer += 2;
        break;

      case MzsdOp.Volume:
        this.volume = Math.min(Math.max(data[this.pointer++], 0), 15);
        this.venvIndex = -1;
        this.fineVolume = false; // v 指定で @v モード解除 (後勝ち)
        this.attenuation = 15 - this.volume;
        this.writeAttenuation();
        break;

      case MzsdOp.FmVolume:
        // FM 専用音量 (@v コマンド): 即値指定でエンベロープ解除 (OpVolume と同一挙動)
        this.fmVolume = Math.min(Math.max(data[this.pointer++], 0), 127);
        this.fineVolume = true;
        this.venvIndex = -1;
        this.writeAttenuation();
        break;

      case MzsdOp.Venv: {
        const id = data[this.pointer++];
        if (id === 0xff || this.song.volumeEnvelopes.length === 0) {
          this.venvIndex = -1;
          this.venvReleasing = false;
          this.fineVolume = false; // エンベロープ / 解除指定で @v モード解除 (後勝ち)
          this.attenuation = 15 - this.volume;
          this.writeAttenuation();
        } else {
          this.venvIndex = Math.min(id, this.song.volumeEnvelopes.length - 1);
          this.venvPos = 0;
          this.venvReleasing = false;
          this.fineVolume = false; // エンベロープ / 解除指定で @v モード解除 (後勝ち)
        }

        break;
      }

      case MzsdOp.Penv: {
        const id = data[this.pointer++];
        this.penvIndex =
          id === 0xff || this.song.pitchEnvelopes.length === 0
            ? -1
            : Math.min(id, this.song.pitchEnvelopes.length - 1);
        this.penvPos = 0;
        this.penvValue = 0;
        break;
      }

      case MzsdOp.Sweep:
        this.sweep = toSignedByte(data[this.pointer++]);
        break;

      case MzsdOp.Detune:
        this.detune = readInt16(data, this.pointer);
        this.pointer += 2;
        break;

      case MzsdOp.Transpose:
        this.transpose = toSignedByte(data[this.pointer++]);
        break;

      case MzsdOp.Pan:
        // ステレオ定位 (0: 無出力 / 1: 左 / 2: 右 / 3: 左右)。FM トラックのみ即時反映
        this.pan = data[this.pointer++] & 3;
        if (this.isFm) {
          this.writeFmPan();
        }

        break;

      case MzsdOp.Tone:
        // FM 音色選択: レジスタへ適用する
        this.fmToneIndex = data[this.pointer++];
        if (this.isFm && this.fmToneIndex >= 0 && this.fmToneIndex < this.song.fmTones.length) {
          this.applyFmTone(this.song.fmTones[this.fmToneIndex]);
        }

        break;

      case MzsdOp.NoiseCtl: {
        const flags = data[this.pointer++];
        if (this.isNoise) {
          // N1 / N2: bit0 = ノイズ波形 (@WN)
          this.noiseWhite = flags & 1;
          this.applyNoiseMode();
        } else if (this.isDcsgTone3) {
          // P3 / P6: ノイズ統合モード (@IN)
          this.noiseIntegrate = flags;
          this.applyNoiseIntegrate();
        }

        break;
      }

      case MzsdOp.LoopStart:
        if (this.loopDepth < TrackSequencer.maxLoopDepth) {
          this.loopPositions[this.loopDepth] = this.pointer;
          this.loopRemaining[this.loopDepth] = -1;
          this.loopDepth++;
        }

        break;

      case MzsdOp.LoopEnd: {
        const count = data[this.pointer++];
        if (this.loopDepth > 0) {
          const depth = this.loopDepth - 1;
          if (this.loopRemaining[depth] < 0) {
            this.loopRemaining[depth] = count;
          }

          this.loopRemaining[depth]--;
          if (this.loopRemaining[depth] > 0) {
            this.pointer = this.loopPositions[depth];
          } else {
            this.loopDepth = depth;
          }
        }

        break;
      }

      case MzsdOp.TrackEnd:
        this.ended = true;
        this.silence();
        break;

      default:
        // 不明命令はデータ破損の可能性が高いためトラックを停止する
        this.ended = true;
        this.silence();
        break;
    }
  }

  private startNote(note: number): void {
    this.noteOn = true;
    this.sweepElapsed = 0;
    this.attenuation = 15 - this.volume;
    const resolvedMidi = Math.min(Math.max(note + this.transpose, 0), 127);
    this.currentMidiNoteValue = resolvedMidi;
    this.noteAttackCount++;
    if (this.venvIndex >= 0) {
      this.venvPos = 0;
      this.venvReleasing = false;
    }

    if (this.penvIndex >= 0) {
      this.penvPos = 0;
    }

    const freq = TrackSequencer.noteFrequency(note + this.transpose);

    if (this.isBeep) {
      this.baseCounter = Math.min(Math.max(Math.round(BeepChip.ClockHz / freq), 1), 65535);
      this.applyPitchFrame();
    } else if (this.isFm) {
      // FM: ピッチ内部値 (C4 = 0、1 semitone = 64) を基準に KC/KF へ展開する
      this.basePitch = (note + this.transpose - 60) * FM_PITCH_UNIT;
      this.applyPitchFrame();
      this.writeAttenuation();

      // Key On (4 オペレータすべて): $08 = slot bits (bit3-6) + channel (bit0-2)
      this.chips.fm.setReg(0x08, 0x78 | this.fmChannel);
    } else if (this.isNoise) {
      // ノイズの音程 → 非連動時の分周ヒント (音名で 3 段階: c〜d# = 低 / e〜f# = 中 / g〜b = 高)
      this.noiseRateHint = DcsgChip.noiseRateForNote(note + this.transpose);
      this.applyNoiseMode();
    } else if (this.dcsg !== null) {
      // トーン (P1-P6)。統合モード中の P3 / P6 は tone2 へ 15 倍周波数の period を書き込み、
      // 15-bit 周期ノイズの基本波が音符の音程と一致するように駆動する
      this.basePeriod =
        this.isDcsgTone3 && this.noiseIntegrate !== 0
          ? DcsgChip.noiseIntegratePeriodForFrequency(freq)
          : this.periodFor(freq);
      this.applyPitchFrame();
    }

    this.writeAttenuation();
  }

  /** ノイズ波形をレジスタへ反映する (N1 / N2 トラック用)。 */
  private applyNoiseMode(): void {
    if (this.dcsg === null) {
      return;
    }

    this.dcsg.chip.setNoiseControl(this.noiseWhite === 1, this.noiseRateHint);
  }

  /**
   * トーン 3 のノイズ統合モード (@IN) をレジスタへ反映する (P3 / P6 トラック用)。
   * 統合中はノイズチャンネルが tone2 の周波数レジスタ (= 目標音程 × 15) で 1 倍駆動され、
   * 減衰もノイズチャンネルへ切り替わる (writeAttenuation)。トーン 3 自体は無音化する。
   */
  private applyNoiseIntegrate(): void {
    if (this.dcsg === null) {
      return;
    }

    if (this.noiseIntegrate !== 0) {
      // 統合開始: 波形はモード値 (1 = periodic / 2 = white)、クロックは tone2 連動 (rate 3)
      this.dcsg.chip.setNoiseControl(this.noiseIntegrate === 2, 3);
    } else {
      // 統合解除: ノイズチャンネルを解放 (無音化) し、トーン 3 を通常出力へ戻す
      this.dcsg.chip.setAttenuation(3, 15);
      this.writeAttenuation();
    }
  }

  /** スイープ / ピッチエンベロープ / ディチューンを反映してレジスタへ書き込む。 */
  private applyPitchFrame(): void {
    if (!this.noteOn) {
      return;
    }

    // 単位は「レジスタ値の差分、+ = 音程上昇」(mml_envelope_spec.md §6)
    const pitchUp = this.detune + this.penvValue + this.sweep * this.sweepElapsed;

    if (this.isBeep) {
      // BEEP はカウンタ値へ直接加算 (カウンタ増加 = 音程下降)
      this.chips.beep.setCounter(Math.min(Math.max(this.baseCounter + pitchUp, 1), 65535));
    } else if (this.isFm) {
      // FM: ピッチ内部値 (12bit 相当) → KC / KF へ展開
      const { kc, kf } = fmKcKfForPitch(this.basePitch + pitchUp);
      this.chips.fm.setReg(0x28 + this.fmChannel, kc);
      this.chips.fm.setReg(0x30 + this.fmChannel, kf);
    } else if (this.dcsg !== null && !this.isNoise) {
      this.dcsg.chip.setTonePeriod(
        this.dcsg.channel,
        Math.min(Math.max(this.basePeriod - pitchUp, 0), 1023),
      );
    }

    this.sweepElapsed++;
  }

  /** @FM 音色パラメータ (46 個) を OPM レジスタへ展開する (展開式は FmToneRegisters と共有)。 */
  private applyFmTone(tone: FmToneDef): void {
    const state = writeFmToneRegisters(
      tone.parameters,
      this.fmChannel,
      (register, value) => this.chips.fm.setReg(register, value),
      this.pan,
    );
    this.fmAlgFb = state.algFb;
    for (let op = 0; op < 4; op++) {
      this.fmToneLevels[op] = state.toneLevels[op];
    }
  }

  /** ステレオ定位 (p コマンド) を 0x20 レジスタ (RL bit) へ即時反映する。 */
  private writeFmPan(): void {
    this.chips.fm.setReg(0x20 + this.fmChannel, (this.pan << 6) | this.fmAlgFb);
  }

  /** 音量エンベロープを 1 フレーム進め、減衰量へ反映する。 */
  private applyVolumeFrame(): void {
    if (this.venvIndex < 0) {
      return;
    }

    const env = this.song.volumeEnvelopes[this.venvIndex];
    if (env.values.length === 0) {
      this.attenuation = 15;
      this.writeAttenuation();
      return;
    }

    // ノート発音中 / リリース中以外はエンベロープを進めず音量も書き換えない。
    // (ノート外でエンベロープ値を書き出すと、休符なのに音が出てしまうため)
    if (!this.noteOn && !this.venvReleasing) {
      return;
    }

    this.attenuation = 15 - env.values[Math.min(this.venvPos, env.values.length - 1)];

    if (this.venvReleasing) {
      // リリース中はループせず末尾でホールド
      if (this.venvPos < env.values.length - 1) {
        this.venvPos++;
      }
    } else if (this.noteOn) {
      // ノート中はリリース区間 (releaseIndex 以降) に入らず、ループ位置へ戻る
      // (ループ未指定でリリースありの場合はリリース直前でホールド = サステイン)
      const sustainEnd = env.releaseIndex < env.values.length ? env.releaseIndex : env.values.length;
      if (this.venvPos >= sustainEnd - 1) {
        if (env.loopIndex < sustainEnd) {
          this.venvPos = env.loopIndex;
        }
      } else {
        this.venvPos++;
      }
    }

    this.writeAttenuation();
  }

  /** ピッチエンベロープを 1 フレーム進める。 */
  private applyPitchEnvFrame(): void {
    if (this.penvIndex < 0) {
      this.penvValue = 0;
      return;
    }

    const env = this.song.pitchEnvelopes[this.penvIndex];
    if (env.values.length === 0) {
      this.penvValue = 0;
      return;
    }

    this.penvValue = env.values[Math.min(this.penvPos, env.values.length - 1)];

    if (this.penvPos >= env.values.length - 1) {
      if (env.loopIndex < env.values.length) {
        this.penvPos = env.loopIndex;
      }
    } else {
      this.penvPos++;
    }
  }

  /** ゲート終端 / 休符 / トラック終了時のキーオフ。 */
  private keyOff(): void {
    this.noteOn = false;
    this.sweepElapsed = 0;

    if (this.isFm) {
      // Key Off: slot bits を 0 にしたチャンネル指定
      this.chips.fm.setReg(0x08, this.fmChannel);
    }

    if (this.venvIndex >= 0) {
      const env = this.song.volumeEnvelopes[this.venvIndex];
      if (env.releaseIndex < env.values.length) {
        this.venvReleasing = true;
        this.venvPos = env.releaseIndex;
        this.attenuation = 15 - env.values[this.venvPos];
      } else {
        this.venvReleasing = false;
        this.attenuation = 15;
      }
    } else {
      this.attenuation = 15;
    }

    this.writeAttenuation();
  }

  /**
   * トラック終了 / 停止時の消音。
   * リリースの再始動は行わない (終了後に演奏フレームが進まないため、
   * リリース先頭へ巻き戻すと音量が復帰したまま持ち越される)。
   * 部分再生の範囲終端処理 (MzsdSequencer.finishAtRangeEnd) からも呼ばれるため公開。
   */
  silence(): void {
    this.noteOn = false;
    this.sweepElapsed = 0;
    this.venvReleasing = false;

    if (this.isFm) {
      // Key Off: slot bits を 0 にしたチャンネル指定
      this.chips.fm.setReg(0x08, this.fmChannel);
    }

    this.attenuation = 15;
    this.writeAttenuation();
  }

  private writeAttenuation(): void {
    if (this.isBeep) {
      this.chips.beep.setGate(this.attenuation < 15);
    } else if (this.isFm) {
      // v0-15 → 音量オフセット = (15 - v) × 8 / @v0-127 → 音量オフセット = 127 - @v。
      // 音色の OP ごと TL に音量オフセットとフェーダー TL トリムを加算して出力する
      // (OP ごとの TL は変調度を決める音色の核のため、音量値での一括上書きはしない)
      const offset = this.fineVolume ? 127 - this.fmVolume : this.attenuation * 8;
      const trim = this.chips.getFmTrim(this.fmChannel);
      for (let op = 0; op < 4; op++) {
        const tl = Math.min(Math.max(this.fmToneLevels[op] + offset + trim, 0), 127);
        this.chips.fm.setReg(0x60 + (FM_OP_REGISTER_SLOTS[op] << 3) + this.fmChannel, tl);
      }
    } else if (this.dcsg !== null) {
      if (this.isDcsgTone3 && this.noiseIntegrate !== 0) {
        // ノイズ統合中: 発音はノイズチャンネル (このトラックの音量) へ切り替わり、
        // トーン 3 自体は無音化する
        this.dcsg.chip.setAttenuation(3, this.attenuation);
        this.dcsg.chip.setAttenuation(2, 15);
      } else {
        this.dcsg.chip.setAttenuation(this.dcsg.channel, this.attenuation);
      }
    }
  }
}

/** C# の (sbyte) キャスト相当 (0-255 → -128-127)。 */
function toSignedByte(value: number): number {
  return (value << 24) >> 24;
}
