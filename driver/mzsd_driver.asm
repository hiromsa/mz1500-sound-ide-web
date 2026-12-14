; ============================================================================
; MZSD Sound Driver v1.3  (MZ-1500 用 / 内蔵 Z80 コア (Z80dotNet) で実行)
; ============================================================================
; 機能:
;   - MZSD バイナリ音楽データ (docs/specification/binary_music_format_spec.md) を
;     解釈し、DCSG x2 (PSG1 = F2h / PSG2 = F3h)、BEEP (8253 Ch.0)、
;     YM2151 (OPM、I/O 0708h/0709h) で演奏する。
;   - フレーム同期は 60Hz タイマー割り込み駆動 (実機互換):
;     8253 ch1 (BLANK 15.7kHz を count 262 で分周 → 60.1Hz) → ch2 (mode0 count 1、
;     terminal count で OUT2 high) AND 8255 PC2 (INTMSK) → Z80 /INT。
;     IM1 (RST 38h) で ISR に入り、ch2 を再アーム (count 再書き込み → OUT2 low) して
;     から process_frame を 1 フレーム分実行する。メインループは EI / HALT で待機。
;   - 起動時に OUT E0h / E3h でメモリバンクを RAM 側へ切り替える (実機はリセット直後
;     D000h-FFFFh = VRAM/IO 空間のため、OUT E0h なしではワーク 0xF800 台とスタックが
;     書けない。IDE 内蔵環境 (Z80DriverMachine) ではバンク切替は無視され常時 RAM のため
;     同一バイナリが両環境で動作する)。
;   - 対応命令: NOTE / REST / TEMPO / VOLUME / VENV (音量エンベロープ) /
;     PENV (ピッチエンベロープ) / SWEEP / DETUNE / TRANSPOSE /
;     TONE (FM 音色) / PAN (ステレオ定位) / FMVOL (@v: FM 専用音量) /
;     LOOP_START / LOOP_END / TRACK_END + 全体ループ (L)。
;   - FM トラック (9-16 = OPM ch 0-7) は KC/KF 展開によるピッチ、
;     TL = 音色 TL + (att * 8 (v) / 127 - @v (@v)) による音量、@FM 音色 46 パラメータのレジスタ展開に対応。
;   - エンベロープ / スイープ / ディチューンは C# リファレンス実装
;     (TrackSequencer.cs) と同一のフレーム進行で振る舞う (等価性テストで検証)。
;   - 将来の BASIC / ゲーム統合について: 本ドライバは IM1 の RST 38h ベクタ (0038h) を
;     OUT E3h で直接置き換えるスタンドアローン方式。BASIC / ゲーム等の既存割り込み
;     環境と共存する場合は、0038h の既存ハンドラを退避して ISR 末尾でチェーンする方式
;     (または実機の RAM フック 1038h 経由) に init_hook / isr を拡張すること。
; 構成 (メモリ):
;   0x1200        : ドライバ本体 (コード + 周波数テーブル) この後ろに music_data
;   0xF800..      : 制御ブロック / チャンネルワーク (RAM)
;   0xF7FF        : スタックトップ
; ============================================================================

        org     0x1200

; ---- I/O アドレス
PSG1_IO         equ     0xF2            ; PSG1 (左) データポート
PSG2_IO         equ     0xF3            ; PSG2 (右) データポート
BEEP_CTRL       equ     0xE007          ; 8253 コントロール (メモリマップド)
BEEP_CH0        equ     0xE004          ; 8253 Ch.0 カウンタ (メモリマップド)
VSTAT           equ     0xE008          ; ビデオステータス (bit7 = H-BLANK、write bit0 = BEEP ゲート)
FM_ADDR_IO      equ     0x0708          ; YM2151 アドレスポート (データポート = 0x0709)

; ---- 制御ブロック (統合環境から参照される固定アドレス)
;      実機互換配置: IPL システムワーク (0x1000-0x11FF) の後、MonitorHigh 状態でも
;      RAM として読み書きできる領域 (0x1000-0xCFFF) に置く。ロードデータで一時的に
;      上書きされるが、exec 後の init_work で初期化されるため問題ない。
CB_STATUS       equ     0xB000          ; bit0: 演奏中 / bit1: Lループ有効 / bit7: 停止要求
CB_FRAME        equ     0xB001          ; フレームカウンタ (16bit)
CB_TEMPO        equ     0xB003          ; 初期テンポ (quarterFrames >> 1、表示用)
CB_TRACKS       equ     0xB004          ; トラック数 (17)
CB_DATA         equ     0xB005          ; MZSD データ先頭アドレス (16bit)
CB_PTRS         equ     0xB008          ; 17ch x 2B: 現在データオフセット (演奏位置ハイライト用)
CB_CURI         equ     0xB02A          ; 処理中チャンネル番号 (内部ワーク)
CB_LOOPS        equ     0xB02B          ; 17ch x 2B: 全体ループ (L) 復帰オフセット
CB_VENV         equ     0xB050          ; 音量エンベロープテーブル絶対アドレス (16bit)
CB_VCNT         equ     0xB052          ; 音量エンベロープエントリ数
CB_PENV         equ     0xB053          ; ピッチエンベロープテーブル絶対アドレス (16bit)
CB_PCNT         equ     0xB055          ; ピッチエンベロープエントリ数
CB_FM           equ     0xB056          ; FM 音色テーブル絶対アドレス (16bit)
CB_FMCNT        equ     0xB058          ; FM 音色エントリ数
CH_BLOCKS       equ     0xB060          ; 17ch チャンネルブロック (64B x 17 = 1088B, 0xB060-0xB49F)
; ---- 先読み＆ISR先頭同時フラッシュ用ステージングワーク (0xB4A0-0xB4D9, LSTACK_BASE=0xB600 の手前)
BUF_STAGE_MODE  equ     0xB4A0          ; 1B: 0 = 直接HW書込 (init/stop時), 1 = ダブルバッファ蓄積 (process_frame時)
BUF_READY       equ     0xB4A1          ; 1B: 1 = フラッシュ待ちの先読みフレームが準備完了
STAGE_PLAY_ACT  equ     0xB4A2          ; 1B: フラッシュ後に STAT_PLAY を継続するか (1=継続 / 0=終了)
STAGE_FRAME     equ     0xB4A3          ; 2B: 先読みフレーム番号
FM_KEYON_MASK   equ     0xB4A5          ; 1B: bit0-7 = フラッシュ末尾で同時 Key-On (0x08 <- 0x78|ch) する FM ch
STAGE_BEEP_FLG  equ     0xB4A6          ; 1B: bit0 = カウンタ変更あり, bit1 = ゲート変更あり
STAGE_BEEP_LO   equ     0xB4A7          ; 1B: 8253 ch0 カウンタ LSB
STAGE_BEEP_HI   equ     0xB4A8          ; 1B: 8253 ch0 カウンタ MSB
STAGE_BEEP_GATE equ     0xB4A9          ; 1B: VSTAT ゲート値 (0 or 1)
BUF_FM_PTR      equ     0xB4AA          ; 2B: FM 設定キュー書込位置
BUF_PSG_PRE_PTR equ     0xB4AC          ; 2B: PSG 音程/ノイズ設定キュー書込位置
BUF_PSG_ATT_PTR equ     0xB4AE          ; 2B: PSG 減衰量 (同時発音トリガ) キュー書込位置
STAGE_PTRS      equ     0xB4B0          ; 34B: 17ch x 2B 先読み後の CB_PTRS (0xB4B0-0xB4D1)
PF_ANY_ACTIVE   equ     0xB4D2          ; 1B: process_frame 中に未終了トラックがあったか
TMP_CH_TL       equ     0xB4D4          ; 4B: apply_fm_tone 用 OP0-3 TL 一時退避
FM_CACHE_FLG    equ     0xB4D8          ; 8B: 事前構築済み FM 音色キャッシュ有効フラグ (@0..@7)
BUF_STAGE_END   equ     0xB4E0          ; init_work で 0xB001..0xB4DF を一括ゼロクリア
FM_CACHE_DATA   equ     0xB4E0          ; 8 x 32B = 256B (0xB4E0-0xB5DF、LSTACK_BASE=0xB600 未満)
FM_CACHE_MAX    equ     8

LSTACK_BASE     equ     0xB600          ; ループスタック (17ch x 8深度 x 3B = 408B, 0xB600-0xB797)
; ※ 0xB800-0xB8FF は qdf_vfd_player.asm のワーク領域、SP = 0xBFFF
; ---- ダブルバッファ本体 (0xB900-0xBDD0: VFD ワーク 0xB8FF とスタック間の空き RAM)
BUF_FM_BASE     equ     0xB900          ; FM 事前設定 [reg, val] x 最大 450 件 (0xB900-0xBC84)
BUF_FM_END      equ     0xBC84
BUF_FM_END_HI   equ     0xBC
BUF_FM_END_LO   equ     0x84
BUF_FM_SAFE_HI  equ     0xBC            ; 0xBC84 - 60 = 0xBC48 (1音色25+TL4+P2=31書込の余裕境界)
BUF_FM_SAFE_LO  equ     0x48
BUF_PSG_PRE_BASE equ    0xBC90          ; PSG 音程/ノイズ [port, val] x 最大 96 件 (0xBC90-0xBD50)
BUF_PSG_PRE_END equ     0xBD50
BUF_PSG_ATT_BASE equ    0xBD50          ; PSG 減衰量/発音ラッチ [port, val] x 最大 64 件 (0xBD50-0xBDD0)
BUF_PSG_ATT_END equ     0xBDD0

STAT_PLAY       equ     0x01
STAT_LOOP       equ     0x02
STAT_STOPREQ    equ     0x80
STAT_SKIPFRAME  equ     0x40            ; bit6: 次の 1 INT で process_frame をスキップ (ブート直後の 1 フレーム分)

; ---- チャンネルブロック (IX + 変位)
CH_PTR          equ     0               ; 2B: 現在データオフセット (相対)
CH_LEN          equ     2               ; 2B: ノート残りフレーム
CH_GATE         equ     4               ; 2B: ゲート残りフレーム
CH_NOTE         equ     6               ; 1B: 現在ノート (トランスポーズ適用後)
CH_ATT          equ     7               ; 1B: 現在減衰量 (15 = 無音)
CH_FLAGS        equ     8               ; 1B: bit0 ended / bit1 noise / bit2 beep / bit3 FM
CH_TRANS        equ     9               ; 1B: トランスポーズ (符号付き)
CH_LDEPTH       equ     10              ; 1B: ループ深度 (0-8)
CH_PORT         equ     11              ; 1B: PSG ポート (0xF2 / 0xF3、BEEP は未使用)
CH_DCSG         equ     12              ; 1B: DCSG チャンネル (0-2 = tone、3 = noise)
CH_NOISE        equ     13              ; 1B: N1/N2 = ノイズ波形 (bit0 white) / P3/P6 = 統合モード (0-2)
CH_HINT         equ     14              ; 1B: ノイズ分周ヒント (非連動時)
CH_VOLUME       equ     15              ; 1B: MML 音量 (0-15、15 = 最大)
CH_SIZE         equ     16              ; 基本部サイズ
CH_LPOS         equ     16              ; ループスタック [pos_lo, pos_hi, count] x 8 (24B)
CH_VENV         equ     40              ; 1B: 音量エンベロープ番号 (0xFF = 未使用)
CH_VPOS         equ     41              ; 1B: 音量エンベロープ現在位置
CH_VREL         equ     42              ; 1B: リリース中フラグ (キーオフ後はリリース区間を再生)
CH_PENV         equ     43              ; 1B: ピッチエンベロープ番号 (0xFF = 未使用)
CH_PPOS         equ     44              ; 1B: ピッチエンベロープ現在位置
CH_PVAL         equ     45              ; 2B: ピッチエンベロープ現在値 (符号付き)
CH_SWEEP        equ     47              ; 1B: スイープ速度 (符号付き、発音中フレーム毎に累積加算)
CH_DETUNE       equ     48              ; 2B: ディチューン (符号付き、レジスタ値差分)
CH_PITCH        equ     50              ; 2B: スイープ累積ピッチ変位 (NOTE 開始 / キーオフで 0)
CH_BASEP        equ     52              ; 2B: ノート基準値 (DCSG period / BEEP counter / FM pitch)
CH_TONE         equ     54              ; 1B: TONE (FM 音色番号) 直近値
CH_ALGFB        equ     55              ; 1B: ALG/FB (pan 変更時の 0x20 レジスタ再合成用)
CH_PAN          equ     56              ; 1B: ステレオ定位 (0: 無出力 / 1: 左 / 2: 右 / 3: 左右)
CH_FVOL         equ     57              ; 1B: @v FM 専用音量 (0-127、127 = 最大)
CH_FMODE        equ     58              ; 1B: FM 音量モード (0 = v: オフセット=att*8 / 1 = @v: オフセット=127-@v)
CH_TL           equ     59              ; 4B: 音色 TL x 4 OP (apply_fm_tone で保存、wa_fm で音量オフセットと合成)
CH_PDIRTY       equ     63              ; 1B: ピッチレジスタ再計算が必要か (0=無変化スキップ可 / 1=更新要)
CH_TOTAL        equ     64              ; チャンネルブロック総サイズ (基本部 + ループ + 拡張部)

TRACK_COUNT     equ     17
MAX_LOOP_DEPTH  equ     8

; ============================================================================
; エントリポイント / 初期化
; ============================================================================
entry:
        di
        ; 実機互換構成 (VB リファレンス実装準拠):
        ;   - バンク切替 (OUT E0h-E3h) は一切行わない。MonitorHigh (D000h-FFFFh = VRAM & I/O)
        ;     のまま 8253/8255 の MMIO (E000h-E00Fh) と、0x1000-0xCFFF の RAM を使用する。
        ;   - 割り込みフックは IPL の RAM フック 1039h/103Ah (ROM 0038h が参照) を使う。
        ;   - IDE 内蔵環境 (Z80DriverMachine) は常時 RAM + MMIO 有効のため同一バイナリが動く。
        ld      sp,0xBFFF
        call    init_isr_hook   ; 1039h/103Ah に isr アドレス (IM1 INT フック)
        ld      hl,music_data
        call    load_song
        jp      nz,boot_fail
        call    init_timer      ; 8253 ch1/ch2 + 8255 PC2 (60Hz タイマー割り込み) 設定
        db      0xED,0x56       ; IM 1 (タイマー INT は RST 38h → RAM フック 1039h 経由)
        ei
; @@IDLE_LOOP_BEGIN@@
idle_loop:
        halt                    ; ISR (isr) が 60Hz で process_frame を実行する
        jr      idle_loop
; @@IDLE_LOOP_END@@

boot_fail:
        halt

; ============================================================================
; MZSD 楽曲ロード & 初期化 (hl = MZSD データ先頭アドレス、DI 状態で呼ぶこと)
;   - CB_STATUS bit1 (STAT_LOOP) は呼び出し前の値を保持する
;   - 成功時: Carry = 0 / ヘッダ不正時: Carry = 1
; ============================================================================
load_song:
        push    hl
        call    init_work
        call    init_sound
        pop     hl

        ; ---- MZSD ヘッダ解析
        push    hl
        pop     ix
        ld      a,(ix+0)
        cp      'M'
        jp      nz,ls_fail
        ld      a,(ix+1)
        cp      'Z'
        jp      nz,ls_fail
        ld      a,(ix+2)
        cp      'S'
        jp      nz,ls_fail
        ld      a,(ix+3)
        cp      'D'
        jp      nz,ls_fail

        ld      (CB_DATA),hl
        ld      a,(ix+5)                ; トラック数
        ld      (CB_TRACKS),a
        ld      a,(ix+6)                ; 初期テンポ lo
        srl     a                       ; >> 1 (表示用に精度を落とす)
        ld      e,a
        ld      a,(ix+7)                ; hi
        rr      a
        ld      a,e
        ld      (CB_TEMPO),a

        ; ---- エンベロープテーブルの絶対アドレスを CB へ保存
        ld      e,(ix+12)               ; 音量エンベロープテーブル offset lo
        ld      d,(ix+13)
        ld      hl,(CB_DATA)
        add     hl,de
        ld      (CB_VENV),hl
        ld      a,(ix+14)
        ld      (CB_VCNT),a
        ld      e,(ix+15)               ; ピッチエンベロープテーブル offset lo
        ld      d,(ix+16)
        ld      hl,(CB_DATA)
        add     hl,de
        ld      (CB_PENV),hl
        ld      a,(ix+17)
        ld      (CB_PCNT),a
        ld      e,(ix+18)               ; FM 音色テーブル offset lo
        ld      d,(ix+19)
        ld      hl,(CB_DATA)
        add     hl,de
        ld      (CB_FM),hl
        ld      a,(ix+20)
        ld      (CB_FMCNT),a

        ; トラックオフセットテーブル絶対アドレス
        ld      e,(ix+10)
        ld      d,(ix+11)
        ld      hl,(CB_DATA)
        add     hl,de

        ; ---- チャンネル初期化 (トラックテーブル走査)
        ld      ix,CH_BLOCKS
        ld      bc,0                    ; bc = トラック番号
init_tracks:
        ld      a,(hl)                  ; dataOffset lo
        ld      (ix+CH_PTR),a           ; 相対オフセットのまま保存
        inc     hl
        ld      a,(hl)                  ; dataOffset hi
        ld      (ix+CH_PTR+1),a
        inc     hl                      ; loopOffset lo へ
        ld      a,(hl)
        ld      e,a
        inc     hl
        ld      a,(hl)                  ; loopOffset hi
        ld      d,a
        inc     hl                      ; 次エントリ (dataOffset lo) へ
        push    hl                      ; [B] 一時退避
        ld      hl,CB_LOOPS
        add     hl,bc
        add     hl,bc                   ; hl = CB_LOOPS + i*2
        ld      (hl),e
        inc     hl
        ld      (hl),d
        pop     hl                      ; [B] 次エントリ
        ld      a,c
        call    init_ch_regs
        ld      de,CH_TOTAL
        add     ix,de
        inc     bc
        ld      a,c
        cp      TRACK_COUNT
        jp      c,init_tracks

        ; 演奏開始 (Player が CB_STATUS へ設定した L ループ ビット (bit1) を保持)。
        ; bit6 (STAT_SKIPFRAME) を立てて最初の 1 INT を re-arm のみにし、IDE (旧 H-BLANK
        ; ポーリング実装) と同じ「ブート完了後の最初の runFrame で frame 0 を処理」に揃える。
        ld      a,(CB_STATUS)
        and     STAT_LOOP
        or      STAT_PLAY
        set     6,a
        ld      (CB_STATUS),a
        call    sync_ptrs
        xor     a                       ; Z = 1 (成功)
        ret
ls_fail:
        ld      a,1
        or      a                       ; Z = 0 (失敗)
        ret

; ============================================================================
; タイマー割り込みハンドラ (IM1 / RST 38h → RAM フック 1039h 経由、60Hz)
;   ダブルバッファ先読み＋ISR先頭同時フラッシュ方式:
;   1) 8253 ch2 を再アーム
;   2) 前フレームで先読み・計算済みのレジスタ＆KON を ISR 先頭で一斉出力 (ジッター極小化)
;   3) 次フレームの楽譜・エンベロープ・音色計算をバッファへ先読みして次 INT を待つ
; ============================================================================
isr:
        push    af
        push    bc
        push    de
        push    hl
        push    ix
        push    iy
        call    timer_rearm
        ld      a,(CB_STATUS)
        bit     7,a                     ; 停止要求?
        jp      nz,isr_stop
        bit     6,a                     ; ブート直後の Frame 0 先読み要求?
        jr      nz,isr_boot_prep
        bit     0,a                     ; 演奏中?
        jr      z,isr_exit
        ld      a,(BUF_READY)
        or      a
        call    nz,flush_frame_buffer   ; 割り込み先頭で一括出力 (全17ch同時発音・定時刻フラッシュ)
        ld      a,(CB_STATUS)
        bit     0,a
        call    nz,prepare_next_frame   ; 次フレームをバッファへ先読み計算
isr_exit:
        pop     iy
        pop     ix
        pop     hl
        pop     de
        pop     bc
        pop     af
        ei
        ret
isr_boot_prep:
        res     6,a
        ld      (CB_STATUS),a
        call    prepare_next_frame      ; Frame 0 を事前計算 (実際の出力は Frame 0 の INT 先頭で行う)
        jr      isr_exit
isr_stop:
        xor     a
        ld      (BUF_READY),a
        ld      (BUF_STAGE_MODE),a
        call    do_stop
        jr      isr_exit

; ---- ステージングバッファを初期化し、次フレーム分を process_frame で計算して溜める
prepare_next_frame:
        ld      hl,BUF_FM_BASE
        ld      (BUF_FM_PTR),hl
        ld      hl,BUF_PSG_PRE_BASE
        ld      (BUF_PSG_PRE_PTR),hl
        ld      hl,BUF_PSG_ATT_BASE
        ld      (BUF_PSG_ATT_PTR),hl
        xor     a
        ld      (FM_KEYON_MASK),a
        ld      (STAGE_BEEP_FLG),a
        ld      (PF_ANY_ACTIVE),a
        ld      hl,(CB_FRAME)
        inc     hl
        ld      (STAGE_FRAME),hl
        ld      a,1
        ld      (BUF_STAGE_MODE),a
        call    process_frame
        xor     a
        ld      (BUF_STAGE_MODE),a
        ld      a,1
        ld      (BUF_READY),a
        ret

; ---- 先読み済みバッファをハードウェアへ一斉出力 (ISR 先頭で実行)
flush_frame_buffer:
        ; === Stage A: 事前設定系レジスタ (FM パラメータ・KeyOff / PSG 音程・ノイズ / BEEP カウンタ) ===
        ld      de,BUF_FM_BASE
        ld      hl,(BUF_FM_PTR)
        or      a
        sbc     hl,de                   ; hl = バイト数 (偶数)
        jr      z,ffb_fm_done
        srl     h
        rr      l                       ; hl = ペア数
        ld      a,h
        or      l
        jr      z,ffb_fm_done
        ex      de,hl                   ; de = ペア数 (<= 450), hl = BUF_FM_BASE
        ld      bc,FM_ADDR_IO           ; 0x0708
        ld      a,e
        and     3
        push    af                      ; [1] 4ペア端数 (0..3)
        srl     d
        rr      e
        srl     d
        rr      e                       ; de = ペア数 / 4 (最大 112 -> e のみ)
        ld      a,d
        or      e
        jr      z,ffb_fm_tail
ffb_fm_loop4:
        ld      a,(hl)                  ; pair 0
        inc     hl
        out     (c),a
        inc     c
        ld      a,(hl)
        inc     hl
        out     (c),a
        dec     c
        ld      a,(hl)                  ; pair 1
        inc     hl
        out     (c),a
        inc     c
        ld      a,(hl)
        inc     hl
        out     (c),a
        dec     c
        ld      a,(hl)                  ; pair 2
        inc     hl
        out     (c),a
        inc     c
        ld      a,(hl)
        inc     hl
        out     (c),a
        dec     c
        ld      a,(hl)                  ; pair 3
        inc     hl
        out     (c),a
        inc     c
        ld      a,(hl)
        inc     hl
        out     (c),a
        dec     c
        dec     e
        jp      nz,ffb_fm_loop4
ffb_fm_tail:
        pop     af                      ; [1] 端数 (0..3)
        or      a
        jr      z,ffb_fm_done
        ld      e,a
ffb_fm_tail_loop:
        ld      a,(hl)                  ; reg
        inc     hl
        out     (c),a                   ; 0x0708
        inc     c
        ld      a,(hl)                  ; val
        inc     hl
        out     (c),a                   ; 0x0709
        dec     c
        dec     e
        jr      nz,ffb_fm_tail_loop
ffb_fm_done:
        ld      hl,BUF_PSG_PRE_BASE
        ld      de,(BUF_PSG_PRE_PTR)
        call    flush_port_val_pairs

        ld      a,(STAGE_BEEP_FLG)
        bit     0,a
        jr      z,ffb_beep_cnt_done
        ld      a,0x36
        ld      (BEEP_CTRL),a
        ld      a,(STAGE_BEEP_LO)
        ld      (BEEP_CH0),a
        ld      a,(STAGE_BEEP_HI)
        ld      (BEEP_CH0),a
ffb_beep_cnt_done:

        ; === Stage B: 発音トリガ (FM KON / PSG ATT / BEEP GATE) を一気に連続出力 ===
        ld      a,(FM_KEYON_MASK)
        or      a
        jr      z,ffb_kon_done
        ld      e,a
        ld      bc,FM_ADDR_IO           ; 0x0708
        ld      d,0x78                  ; slot bits | ch (ch = 0..7)
ffb_kon_loop:
        srl     e
        jr      nc,ffb_kon_next
        ld      a,0x08
        out     (c),a                   ; 0x0708
        inc     c
        out     (c),d                   ; 0x0709 = 0x78 | ch
        dec     c
ffb_kon_next:
        inc     d
        ld      a,e
        or      a
        jr      nz,ffb_kon_loop
ffb_kon_done:

        ld      hl,BUF_PSG_ATT_BASE
        ld      de,(BUF_PSG_ATT_PTR)
        call    flush_port_val_pairs

        ld      a,(STAGE_BEEP_FLG)
        bit     1,a
        jr      z,ffb_beep_gate_done
        ld      a,(STAGE_BEEP_GATE)
        ld      (VSTAT),a
ffb_beep_gate_done:

        ; === Stage C: フレーム番号・ポインタ・終了状態を制御ブロックへ確定反映 ===
        ld      hl,(STAGE_FRAME)
        ld      (CB_FRAME),hl
        ld      hl,STAGE_PTRS
        ld      de,CB_PTRS
        ld      bc,34                   ; 17ch x 2B
        ldir
        ld      a,(STAGE_PLAY_ACT)
        or      a
        jr      nz,ffb_keep_play
        ld      a,(CB_STATUS)
        res     0,a                     ; 全トラック終了につき STAT_PLAY OFF
        ld      (CB_STATUS),a
ffb_keep_play:
        xor     a
        ld      (BUF_READY),a
        ret

; ---- [port(L), val] ペア列を出力: hl = base, de = endPtr
flush_port_val_pairs:
        ex      de,hl                   ; de = base, hl = endPtr
        or      a
        sbc     hl,de
        ret     z
        ret     c
        srl     l                       ; ペア数 (< 128)
        ret     z
        ex      de,hl                   ; hl = base, e = ペア数
        ld      b,0                     ; I/O ポート上位バイト = 0
fpvp_loop:
        ld      c,(hl)
        inc     hl
        ld      a,(hl)
        inc     hl
        out     (c),a
        dec     e
        jr      nz,fpvp_loop
        ret

; ---- 8253 ch2 再アーム: mode0 のカウント再書き込みで OUT2 → low
;      (MonitorHigh のまま MMIO E006h へ書き込むためバンク切替は不要)
timer_rearm:
        push    af
        push    hl
        ld      hl,0xE006       ; 8253 ch2 カウンタ
        ld      (hl),0x07       ; カウント LSB
        ld      (hl),0x01       ; カウント MSB (再設定で OUT2 low → 再カウント開始)
        pop     hl
        pop     af
        ret

; ---- 60Hz タイマー割り込みのセットアップ (VB リファレンス実装準拠)
;   8253 ch1 = mode2 count 1 (BLANK 15.7kHz をカウント)、
;   ch2 = mode0 count 0x107 = 263 (OUT1 の falling edge 263 回後に terminal → OUT2 high → /INT)、
;   8255 PC2 (INTMSK) = 1 で割り込み許可。MonitorHigh のまま MMIO (E000h-E00Fh) に書き込む。
init_timer:
        push    af
        push    hl
        ld      hl,0xE007       ; 8253 コントロールポート
        ld      (hl),0xB0       ; ch2: mode0 (terminal count で OUT high)、LSB→MSB
        ld      (hl),0x74       ; ch1: mode2 (レートジェネレータ)、LSB→MSB
        dec     hl              ; 0xE006h = ch2 カウンタ
        ld      (hl),0x07       ; ch2 カウント = 0x0107 = 263 (LSB)
        ld      (hl),0x01       ; MSB
        dec     hl              ; 0xE005h = ch1 カウンタ
        ld      (hl),0x01       ; ch1 カウント = 1 (LSB)
        ld      (hl),0x00       ; MSB
        ld      a,0x05
        ld      (0xE003),a      ; 8255 コントロール: PC2 (INTMSK) ビットセット
        pop     hl
        pop     af
        ret

; ---- IM1 用割り込みフック: IPL の RAM フック 1039h/103Ah に isr アドレスを書く
;      (ROM 0038h の RST 38h ハンドラが 1039h/103Ah の ISR アドレスへジャンプする。
;       将来 BASIC / ゲーム統合時は、既存フック値の退避とチェーン呼び出しに拡張する)
init_isr_hook:
        push    af
        push    hl
        ld      hl,0x1038       ; INT フック (JP isr の置き場所。実機 IPL が用意済みだが再設定)
        ld      (hl),0xC3       ; JP オペコード
        inc     hl              ; 0x1039
        ld      de,isr
        ld      (hl),e          ; isr アドレス LSB
        inc     hl              ; 0x103A
        ld      (hl),d          ; isr アドレス MSB
        pop     hl
        pop     af
        ret

; ============================================================================
; 1 フレーム分の進行 (IX = チャンネルブロック走査に使用)
; ============================================================================
process_frame:
        ld      ix,CH_BLOCKS
        ld      b,TRACK_COUNT
pf_ch:
        push    bc
        ld      a,TRACK_COUNT
        sub     b                       ; a = チャンネル番号 (0 起)
        ld      (CB_CURI),a
        bit     0,(ix+CH_FLAGS)         ; ended?
        jr      nz,pf_next
        ; 空トラック (dataOffset = 0) は即終了扱い (C# TrackSequencer.Reset 相当)
        ld      a,(ix+CH_PTR)
        or      (ix+CH_PTR+1)
        jr      nz,pf_active
        set     0,(ix+CH_FLAGS)
        jr      pf_next
pf_active:
        call    gate_tick               ; ゲート終端でキーオフ (ノート開始フレームは発音フレームとして数える)
        ; len == 0 ならイベント実行、そうでなければ減算
        ld      a,(ix+CH_LEN)
        ld      l,a
        ld      a,(ix+CH_LEN+1)
        ld      h,a
        ld      a,h
        or      l
        jr      nz,pf_tick
        call    run_events              ; len > 0 になるまで命令を実行
        bit     0,(ix+CH_FLAGS)
        jr      nz,pf_next              ; このフレームで終了した場合はエンベロープ進行をスキップ
        jr      pf_after
pf_tick:
        dec     hl
        ld      a,l
        ld      (ix+CH_LEN),a
        ld      a,h
        ld      (ix+CH_LEN+1),a
pf_after:
        ld      a,1
        ld      (PF_ANY_ACTIVE),a
        call    venv_frame              ; 音量エンベロープ 1 フレーム進行
        call    penv_frame              ; ピッチエンベロープ 1 フレーム進行
        call    pitch_frame             ; スイープ / ディチューン / PENV をレジスタへ反映
pf_next:
        ld      de,CH_TOTAL
        add     ix,de
        pop     bc
        djnz    pf_ch

        ; ---- 全トラック終了判定 (1パス目で記録した PF_ANY_ACTIVE で判定)
        ld      a,(PF_ANY_ACTIVE)
        or      a
        jr      nz,pf_end               ; 進行中あり -> 継続

        ; 全トラック終了: L ループ復帰 or 停止
        ld      a,(CB_STATUS)
        bit     1,a
        jr      z,ps_stop
        call    loop_rewind
        jp      z,ps_stop               ; L (全体ループ) 未定義曲はループ要求でも停止
        jr      pf_end
ps_stop:
        xor     a
        ld      (STAGE_PLAY_ACT),a      ; 次フラッシュ後に STAT_PLAY OFF
        call    sync_ptrs_to_stage
        ret
pf_end:
        ld      a,1
        ld      (STAGE_PLAY_ACT),a
        call    sync_ptrs_to_stage
        ret

do_stop:
        call    all_keyoff
        ld      a,(CB_STATUS)
        res     0,a
        ld      (CB_STATUS),a
        call    sync_ptrs
        ret                             ; 以後 ISR は STAT_PLAY OFF で process_frame をスキップする

; ---- ゲート終端処理 (IX = チャンネル)
gate_tick:
        ld      a,(ix+CH_GATE)
        ld      l,a
        ld      a,(ix+CH_GATE+1)
        ld      h,a
        ld      a,h
        or      l
        ret     z                       ; ゲート残りなし (ノートオフ状態)
        dec     hl
        ld      a,l
                ld      (ix+CH_GATE),a
        ld      a,h
                ld      (ix+CH_GATE+1),a
        ld      a,h
        or      l
        ret     nz                      ; まだゲート中
        call    do_keyoff               ; キーオフ (venv 有効時はリリース区間へ)
        ret

; ---- 全チャンネルのキーオフ (音源消音)
all_keyoff:
        push    bc
        push    ix
        ld      ix,CH_BLOCKS
        ld      b,TRACK_COUNT
ak_loop:
        push    bc
        ld      a,15
        ld      (ix+CH_ATT),a
        call    write_att
        ld      de,CH_TOTAL
        add     ix,de
        pop     bc
        djnz    ak_loop
        pop     ix
        pop     bc
        ret

; ---- 全チャンネルの現在 ptr を制御ブロック / ステージング先へコピー
sync_ptrs_to_stage:
        push    hl
        ld      hl,STAGE_PTRS
        jr      sp_common
sync_ptrs:
        push    hl
        ld      hl,CB_PTRS
sp_common:
        push    bc
        push    de
        push    ix
        ld      ix,CH_BLOCKS
        ld      b,TRACK_COUNT
sp_loop:
        ld      e,(ix+CH_PTR)
        ld      d,(ix+CH_PTR+1)
        ld      (hl),e
        inc     hl
        ld      (hl),d
        inc     hl
        ld      de,CH_TOTAL
        add     ix,de
        djnz    sp_loop
        pop     ix
        pop     de
        pop     bc
        pop     hl
        ret

; ---- 全体ループ (L) 復帰: loopOffset > 0 のチャンネルを復帰点へリセット
;      復帰したチャンネルが 1 つも無い場合は Z を返す (呼び出し側は演奏停止へ分岐)
loop_rewind:
        push    bc
        push    de
        push    hl
        push    ix
        ld      ix,CH_BLOCKS
        ld      hl,CB_LOOPS
        ld      b,TRACK_COUNT
        xor     a                       ; a bit0 = 復帰実施フラグ
lr_loop:
        push    bc
        push    af
        ld      e,(hl)
        inc     hl
        ld      d,(hl)
        inc     hl
        ld      a,d
        or      e
        jr      z,lr_next               ; L なし
        ld      (ix+CH_PTR),e
        ld      (ix+CH_PTR+1),d
        ld      (ix+CH_LEN),0
        ld      (ix+CH_LEN+1),0
        ld      (ix+CH_GATE),0
        ld      (ix+CH_GATE+1),0
        ld      (ix+CH_LDEPTH),0
        res     0,(ix+CH_FLAGS)         ; ended クリア
        ld      (ix+CH_VREL),0          ; リリース状態解除 (C# Reset 相当)
        call    do_keyoff               ; キーオフ (リセット相当)
        pop     af
        set     0,a                     ; 復帰実施
        jr      lr_cont
lr_next:
        pop     af
lr_cont:
        ld      de,CH_TOTAL
        add     ix,de
        pop     bc
        djnz    lr_loop
        pop     ix
        pop     hl
        pop     de
        pop     bc
        or      a                       ; Z = 復帰チャンネルなし
        ret

; ============================================================================
; MZSD イベント実行 (IX = チャンネル)。len > 0 になる (NOTE / REST / 終了) まで回す。
; ============================================================================
run_events:
        ld      a,(ix+CH_PTR)
        ld      l,a
        ld      a,(ix+CH_PTR+1)
        ld      h,a
        ld      de,(CB_DATA)
        add     hl,de                   ; hl = 絶対データポインタ
re_loop_hl:
        ld      a,(hl)
        inc     hl
        cp      0x10
        jp      nc,ev_end
        push    hl                      ; データポインタをスタックへ退避
        add     a,a
        ld      e,a
        ld      d,0
        ld      hl,ev_table
        add     hl,de
        ld      e,(hl)
        inc     hl
        ld      d,(hl)
        ex      de,hl                   ; hl = ハンドラアドレス
        ex      (sp),hl                 ; (sp) = ハンドラ, hl = データポインタ
        ret                             ; ハンドラへジャンプ (hl = オペランド先頭)

ev_table:
        dw      ev_note                 ; 0x00
        dw      ev_rest                 ; 0x01
        dw      ev_skip2                ; 0x02 TEMPO
        dw      ev_volume               ; 0x03
        dw      ev_venv                 ; 0x04
        dw      ev_penv                 ; 0x05
        dw      ev_sweep                ; 0x06
        dw      ev_detune               ; 0x07
        dw      ev_transpose            ; 0x08
        dw      ev_tone                 ; 0x09
        dw      ev_noisectl             ; 0x0A
        dw      ev_loopstart            ; 0x0B
        dw      ev_loopend              ; 0x0C
        dw      ev_pan                  ; 0x0D
        dw      ev_end                  ; 0x0E
        dw      ev_fvol                 ; 0x0F

; ---- NOTE: note(1) len(2) gate(2)
ev_note:
        ld      a,(hl)
        ex      af,af'                  ; a' = note
        inc     hl
        ld      c,(hl)
        inc     hl
        ld      b,(hl)                  ; bc = len
        inc     hl
        push    bc                      ; [1] len
        ld      c,(hl)
        inc     hl
        ld      b,(hl)                  ; bc = gate
        inc     hl
        push    bc                      ; [2] gate
        call    update_ptr              ; hl -> ix+CH_PTR
        pop     bc                      ; [2] bc = gate
        pop     de                      ; [1] de = len
        ; gate = min(gate, len)
        ld      l,c
        ld      h,b                     ; hl = gate
        push    de
        or      a                       ; cy クリア
        sbc     hl,de                   ; hl = gate - len
        pop     de
        jr      c,ev_n_ok               ; gate < len
        ld      b,d
        ld      c,e                     ; gate = len
ev_n_ok:
        ld      (ix+CH_GATE),c
        ld      (ix+CH_GATE+1),b
        ; len == 0 は 1 に補正し、実行フレーム分を即時消費 (C# TrackSequencer.Tick 相当)
        ld      a,d
        or      e
        jr      nz,ev_n_l
        ld      de,1
ev_n_l:
        dec     de
        ld      (ix+CH_LEN),e
        ld      (ix+CH_LEN+1),d
        ; att = 15 - volume (発音時に復帰)
        ld      a,15
        sub     (ix+CH_VOLUME)
        ld      (ix+CH_ATT),a
        ; venv / penv をノート先頭へ戻す、スイープ累積リセット (C# StartNote 相当)
        ld      a,(ix+CH_VENV)
        cp      0xFF
        jr      z,en_nov
        ld      (ix+CH_VPOS),0
        ld      (ix+CH_VREL),0
en_nov:
        ld      a,(ix+CH_PENV)
        cp      0xFF
        jr      z,en_nop
        ld      (ix+CH_PPOS),0
        ld      (ix+CH_PVAL),0
        ld      (ix+CH_PVAL+1),0
en_nop:
        xor     a
        ld      (ix+CH_PITCH),a
        ld      (ix+CH_PITCH+1),a
        ld      (ix+CH_PDIRTY),a
        bit     3,(ix+CH_FLAGS)         ; FM は play_fm 内で DETUNE 加算済み
        jr      nz,en_pd_ok
        ld      a,(ix+CH_DETUNE)
        or      (ix+CH_DETUNE+1)
        jr      z,en_pd_ok
        ld      (ix+CH_PDIRTY),1        ; DCSG / BEEP の DETUNE!=0 は pitch_frame で反映
en_pd_ok:
        ex      af,af'                  ; a = note
        add     a,(ix+CH_TRANS)
        call    play_note
        ret

; ---- REST: len(2)
ev_rest:
        ld      c,(hl)
        inc     hl
        ld      b,(hl)
        inc     hl
        ld      a,b
        or      c
        jr      nz,er_l
        ld      bc,1
er_l:
        dec     bc                      ; 実行フレーム分を即時消費 (C# Tick 相当)
        ld      (ix+CH_LEN),c
        ld      (ix+CH_LEN+1),b
        ; ノート発音中のみキーオフする (TS TrackSequencer と同一判定)。
        ld      a,(ix+CH_GATE)
        or      (ix+CH_GATE+1)
        jr      z,er_nk
        push    hl
        call    do_keyoff               ; キーオフ (venv 有効時はリリース区間へ)
        pop     hl
er_nk:
        call    update_ptr
        ret

; ---- VOLUME: v(1)
ev_volume:
        ld      a,(hl)
        inc     hl
        cp      16
        jr      c,ev_v1
        ld      a,15
ev_v1:
        ld      (ix+CH_VOLUME),a
        ld      (ix+CH_FMODE),0         ; v 指定で @v モード解除 (C# OpVolume 相当)
        ld      (ix+CH_VENV),0xFF       ; 音量指定でエンベロープ解除 (C# OpVolume 相当)
        ld      (ix+CH_VREL),0
        neg
        add     a,15                    ; att = 15 - volume
        ld      (ix+CH_ATT),a
        push    hl
        call    write_att
        pop     hl
        jp      re_loop_hl

; ---- VENV: id(1) (0xFF = 解除)
ev_venv:
        ld      e,(hl)
        inc     hl
        ld      a,(CB_VCNT)
        or      a
        jr      z,ev_venv_off           ; テーブル無し
        ld      a,e
        cp      0xFF
        jr      z,ev_venv_off           ; 解除指定
        ld      (ix+CH_VENV),a
        ld      (ix+CH_VPOS),0
        ld      (ix+CH_VREL),0
        ld      (ix+CH_FMODE),0         ; エンベロープ指定で @v モード解除
        jp      re_loop_hl
ev_venv_off:
        ld      (ix+CH_VENV),0xFF
        ld      (ix+CH_VREL),0
        ld      (ix+CH_FMODE),0         ; エンベロープ指定で @v モード解除
        ld      a,15
        sub     (ix+CH_VOLUME)
        ld      (ix+CH_ATT),a
        push    hl
        call    write_att
        pop     hl
        jp      re_loop_hl

; ---- PENV: id(1) (0xFF = 解除)
ev_penv:
        ld      e,(hl)
        inc     hl
        ld      a,(CB_PCNT)
        or      a
        jr      z,ev_penv_off           ; テーブル無し
        ld      a,e
        cp      0xFF
        jr      z,ev_penv_off           ; 解除指定
        ld      (ix+CH_PENV),a
        jr      ev_penv_common
ev_penv_off:
        ld      (ix+CH_PENV),0xFF
ev_penv_common:
        ld      (ix+CH_PPOS),0
        ld      (ix+CH_PVAL),0
        ld      (ix+CH_PVAL+1),0
        ld      (ix+CH_PDIRTY),1
        jp      re_loop_hl

; ---- SWEEP: val(1) (符号付き)
ev_sweep:
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_SWEEP),a
        jp      re_loop_hl

; ---- DETUNE: val(2) (符号付き)
ev_detune:
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_DETUNE),a
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_DETUNE+1),a
        ld      (ix+CH_PDIRTY),1
        jp      re_loop_hl

; ---- オペランド読み飛ばし (1B / 2B)

ev_skip1:
        inc     hl
        jp      re_loop_hl

ev_skip2:
        inc     hl
        inc     hl
        jp      re_loop_hl

; ---- TRANSPOSE: val(1)
ev_transpose:
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_TRANS),a
        jp      re_loop_hl

; ---- TONE: id(1) — FM 音色選択 (FM トラックのみレジスタ適用、C# OpTone 相当)
ev_tone:
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_TONE),a
        ld      e,a                     ; e = 音色番号
        ld      a,(ix+CH_FLAGS)
        bit     3,a
        jr      z,ev_tone_n
        ld      a,(CB_FMCNT)
        or      a
        jr      z,ev_tone_n             ; 音色テーブル無し
        ld      b,a                     ; b = 音色数 (C# fmTones.length と同一)
        ld      a,e
        cp      b
        jr      nc,ev_tone_n            ; 番号 >= 音色数 -> スキップ (C# 同一)
        ld      a,e
        call    apply_fm_tone
ev_tone_n:
        jp      re_loop_hl

; ---- NOISECTL: flags(1)
ev_noisectl:
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_NOISE),a
        bit     1,(ix+CH_FLAGS)
        jr      z,enc_t2
        push    hl
        call    apply_noise             ; ノイズトラックは即レジスタ反映
        pop     hl
        jp      re_loop_hl
enc_t2:
        ld      a,(ix+CH_DCSG)
        cp      2
        jp      nz,re_loop_hl           ; トーン 3 以外は状態保持のみ
        push    hl
        call    apply_noise_integrate   ; 統合モードを即レジスタ反映
        pop     hl
        jp      re_loop_hl

; ---- PAN: val(1) (0: 無出力 / 1: 左 / 2: 右 / 3: 左右出力)
ev_pan:
        ld      a,(hl)
        inc     hl
        and     0x03
        ld      (ix+CH_PAN),a
        rrca
        rrca                            ; pan << 6
        or      (ix+CH_ALGFB)
        bit     3,(ix+CH_FLAGS)
        jp      z,re_loop_hl            ; FM 以外は状態保持のみ
        push    hl
        ld      d,(ix+CH_PORT)          ; d = FM チャンネル (0-7)
        ld      c,a
        ld      a,0x20
        add     a,d
        call    write_fm                ; RL bit を更新 (FB/ALG は現状維持)
        pop     hl
        jp      re_loop_hl

; ---- FMVOL: vol(1) — @v FM 専用音量 (0-127、127 = 最大)
ev_fvol:
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_FVOL),a
        ld      (ix+CH_FMODE),1
        ld      (ix+CH_VENV),0xFF       ; 即値指定でエンベロープ解除 (C# OpFmVolume 相当)
        ld      (ix+CH_VREL),0
        push    hl
        call    write_att
        pop     hl
        jp      re_loop_hl

; ---- LOOP_START
ev_loopstart:
        ld      a,(ix+CH_LDEPTH)
        cp      MAX_LOOP_DEPTH
        jp      nc,re_loop_hl           ; 深すぎる場合はネスト無視
        push    hl                      ; [1] 絶対位置 (LOOP_START 直後)
        ld      de,(CB_DATA)
        or      a
        sbc     hl,de                   ; hl = 相対位置
        push    hl                      ; [2]
        ld      e,(ix+CH_LDEPTH)
        call    ls_addr_d               ; hl = ループスタックエントリ (深度は e で渡す)
        pop     de                      ; [2] de = 相対位置
        ld      (hl),e
        inc     hl
        ld      (hl),d
        inc     hl
        ld      (hl),0xFF               ; remaining 未初期化マーク
        ld      a,(ix+CH_LDEPTH)
        inc     a
        ld      (ix+CH_LDEPTH),a
        pop     hl                      ; [1]
        jp      re_loop_hl

; ---- LOOP_END: count(1)
ev_loopend:
        ld      c,(hl)                  ; c = count
        inc     hl
        ld      a,(ix+CH_LDEPTH)
        or      a
        jp      z,re_loop_hl            ; 深度 0 -> 無視
        dec     a
        push    hl                      ; [1] LOOP_END 直後
        push    bc                      ; [2] count
        ld      e,a
        push    de                      ; [3] depth index
        call    ls_addr_d               ; hl = エントリ (e = depth)
        inc     hl
        inc     hl
        ld      a,(hl)
        cp      0xFF
        jr      nz,ele_h
        ld      (hl),c                  ; remaining = count (初回)
ele_h:
        dec     (hl)                    ; remaining--
        ld      a,(hl)
        or      a
        jr      z,ele_done              ; remaining == 0 -> ネスト終了
        ; ジャンプ (depth 変更なし)
        dec     hl
        dec     hl
        ld      e,(hl)
        inc     hl
        ld      d,(hl)                  ; de = 相対位置
        pop     hl                      ; [3] discard
        pop     bc                      ; [2] discard
        pop     hl                      ; [1] discard
        ld      hl,(CB_DATA)
        add     hl,de                   ; hl = ジャンプ先絶対位置
        jp      re_loop_hl
ele_done:
        pop     de                      ; [3] depth index
        ld      a,e
        ld      (ix+CH_LDEPTH),a        ; depth--
        pop     bc                      ; [2]
        pop     hl                      ; [1] LOOP_END 直後
        jp      re_loop_hl

; ---- TRACK_END / 不明命令: トラック終了
ev_end:
        dec     hl
        call    update_ptr
        set     0,(ix+CH_FLAGS)
        call    end_silence             ; 無音へ固定 (リリース再始動は行わない)
        ret

; ---- 現在の hl (絶対) を ix+CH_PTR へ相対で保存
update_ptr:
        push    de
        ld      de,(CB_DATA)
        or      a
        sbc     hl,de
        ld      a,l
                ld      (ix+CH_PTR),a
        ld      a,h
                ld      (ix+CH_PTR+1),a
        pop     de
        ret

; ---- ループスタックエントリアドレス
;   ls_addr_d: e = depth / ls_addr: a = depth  ->  hl = LSTACK_BASE + cur*24 + depth*3
ls_addr_d:
        push    af
        ld      a,e
        call    ls_addr
        pop     af
        ret

ls_addr:
        push    de
        ld      e,a
        add     a,a
        add     a,e                     ; a = depth*3
        ld      e,a
        ld      d,0
        ld      hl,LSTACK_BASE
        add     hl,de
        ld      a,(CB_CURI)
        add     a,a
        ld      e,a
        add     a,a
        add     a,e                     ; cur*6
        add     a,a
        add     a,a                     ; cur*24
        ld      e,a
        ld      d,0
        add     hl,de
        pop     de
        ret

; ============================================================================
; 音源出力 (IX = チャンネル)
; ============================================================================
; ---- ノート発音: a = note (トランスポーズ適用前)
play_note:
        push    af
        ld      a,(ix+CH_FLAGS)
        bit     3,a                     ; FM? (clamp せず生値を使うため最初に分岐)
        jr      z,pn_not_fm
        pop     af
        jp      play_fm
pn_not_fm:
        pop     af
        ; clamp (note + transpose) を 0-127 へ
        bit     7,a
        jr      z,pn_nc
        xor     a
        jr      pn_ok
pn_nc:
        cp      128
        jr      c,pn_ok
        ld      a,127
pn_ok:
        ld      (ix+CH_NOTE),a
        bit     2,(ix+CH_FLAGS)         ; BEEP?
        jp      nz,play_beep
        bit     1,(ix+CH_FLAGS)         ; ノイズ?
        jp      nz,play_noise
        jp      play_dcs                ; PSG tone (fall-through 経路を明示)

; ---- FM ノート発音: a = note + transpose (clamp なし、C# StartNote と同一)
play_fm:
        push    bc
        push    de
        push    hl
        ld      l,a
        ld      h,0
        ld      a,(ix+CH_TRANS)         ; transpose 符号で判定 (note+trans > 127 の場合があるため)
        bit     7,a
        jr      z,pfm_pos               ; transpose >= 0 → 結果は必ず正 (0-254)
        bit     7,l                     ; transpose < 0 → 結果が負かチェック
        jr      z,pfm_pos               ; 結果 >= 0 → 正
        ld      h,0xFF                  ; 符号拡張 (結果が負)
pfm_pos:
        ; 表示用に (note + transpose) を 0-127 へクランプして CH_NOTE へ保存
        bit     7,h
        jr      nz,pfm_nzero
        ld      a,h
        or      a
        jr      nz,pfm_nmax
        ld      a,l
        cp      128
        jr      c,pfm_nsave
pfm_nmax:
        ld      a,127
        jr      pfm_nsave
pfm_nzero:
        xor     a
pfm_nsave:
        ld      (ix+CH_NOTE),a
        ld      bc,0xFFC4               ; -60 (C4 基準)
        add     hl,bc                   ; hl = note + transpose - 60
        add     hl,hl
        add     hl,hl
        add     hl,hl
        add     hl,hl
        add     hl,hl
        add     hl,hl                   ; hl = base (1 セミトーン = 64)
        ld      a,l
        ld      (ix+CH_BASEP),a         ; スイープ / PENV / D 用の基準値
        ld      a,h
        ld      (ix+CH_BASEP+1),a
        ; total = base + (detune + pval + スイープ累積) (C# ApplyPitchFrame と同一)
        ld      e,(ix+CH_DETUNE)
        ld      d,(ix+CH_DETUNE+1)
        ld      a,(ix+CH_PVAL)
        add     a,e
        ld      e,a
        ld      a,(ix+CH_PVAL+1)
        adc     a,d
        ld      d,a                     ; de = detune + pval
        ld      c,(ix+CH_PITCH)
        ld      b,(ix+CH_PITCH+1)
        add     hl,bc                   ; + スイープ累積
        add     hl,de                   ; hl = total
        call    fm_pitch_emit           ; KC / KF 出力
        pop     hl
        pop     de
        pop     bc
        call    write_att               ; TL 出力 (ノート開始時の減衰量)
        ld      a,(BUF_STAGE_MODE)
        or      a
        jr      z,pfm_kon_slow
        ld      e,(ix+CH_PORT)
        ld      d,0
        ld      hl,bit_mask_tbl
        add     hl,de
        ld      a,(FM_KEYON_MASK)
        or      (hl)
        ld      (FM_KEYON_MASK),a
        ret
pfm_kon_slow:
        ld      a,(ix+CH_PORT)          ; Key On: slot bits (4 op) + channel
        or      0x78
        ld      c,a
        ld      a,0x08
        call    write_fm
        ret

; ---- DCSG tone: period テーブル -> ベース値保存 + レジスタ出力
;      P3/P6 統合モード (CH_DCSG == 2 かつ CH_NOISE != 0) 中は 15 倍周波数テーブルを使用
play_dcs:
        push    bc
        push    de
        push    hl
        ld      l,a
        ld      h,0
        add     hl,hl                   ; hl = note*2
        ld      de,note_dctbl
        ld      a,(ix+CH_DCSG)
        cp      2
        jr      nz,pd_tbl
        ld      a,(ix+CH_NOISE)
        or      a
        jr      z,pd_tbl
        ld      de,note_dcntbl          ; @IN 統合時は 15 倍周波数の周期テーブルを参照
pd_tbl:
        add     hl,de
        ld      e,(hl)
        inc     hl
        ld      d,(hl)                  ; de = period (0-1023)
        ld      (ix+CH_BASEP),e         ; スイープ / PENV / D 用の基準値
        ld      (ix+CH_BASEP+1),d
        call    write_period
        pop     hl
        pop     de
        pop     bc
        jp      write_att               ; ノート開始時の減衰量も出力 (C# StartNote 相当)

; ---- YM2151 レジスタ書き込み: a = レジスタ番号、c = 値 (全レジスタ保護)
write_fm:
        push    af
        ld      a,(BUF_STAGE_MODE)
        or      a
        jr      nz,wfm_staged
        pop     af
        push    af
        push    bc
        push    de
        ld      e,a
        ld      d,c                     ; de = (レジスタ, 値)
        ld      bc,FM_ADDR_IO           ; 0x0708 (アドレスポート)
        out     (c),e
        inc     c                       ; 0x0709 (データポート)
        out     (c),d
        pop     de
        pop     bc
        pop     af
        ret
wfm_staged:
        pop     af
        push    af
        push    bc
        push    de
        push    hl
        cp      0x08                    ; Key On/Off レジスタはステージ分離する
        jr      nz,wfm_push_pair
        ld      a,c
        and     0x07
        ld      e,a
        ld      d,0
        ld      hl,bit_mask_tbl
        add     hl,de
        ld      e,(hl)                  ; e = 1 << (ch & 7)
        ld      a,c
        and     0x78
        jr      z,wfm_keyoff_mask
        ; Key On -> FM_KEYON_MASK に立ててフラッシュ末尾で全ch同時発音
        ld      hl,FM_KEYON_MASK
        ld      a,(hl)
        or      e
        ld      (hl),a
        jr      wfm_done
wfm_keyoff_mask:
        ; Key Off -> マスクを落とし、事前設定キューへ KeyOff を積む
        ld      a,e
        cpl
        ld      hl,FM_KEYON_MASK
        and     (hl)
        ld      (hl),a
        ld      a,0x08                  ; レジスタ番号復元
wfm_push_pair:
        ld      e,a                     ; e = reg
        ld      hl,(BUF_FM_PTR)
        ld      a,h
        cp      BUF_FM_END_HI
        jr      c,wfm_fit
        jr      nz,wfm_done
        ld      a,l
        cp      BUF_FM_END_LO
        jr      nc,wfm_done
wfm_fit:
        ld      (hl),e
        inc     hl
        ld      (hl),c
        inc     hl
        ld      (BUF_FM_PTR),hl
wfm_done:
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret

bit_mask_tbl:
        db      0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80

; ---- PSG 出力ステージングヘルパ: c = port (0xF2/0xF3), e = 出力バイト (全レジスタ保護)
emit_psg_pre:
        push    af
        ld      a,(BUF_STAGE_MODE)
        or      a
        jr      z,ep_direct
        pop     af
        push    af
        push    hl
        push    de
        push    bc
        ld      b,e                     ; b = val
        ld      a,c                     ; a = port
        ld      hl,(BUF_PSG_PRE_PTR)
        ld      de,BUF_PSG_PRE_END
        jr      stage_pv_common

emit_psg_att:
        push    af
        ld      a,(BUF_STAGE_MODE)
        or      a
        jr      z,ep_direct
        pop     af
        push    af
        push    hl
        push    de
        push    bc
        ld      b,e                     ; b = val
        ld      a,c                     ; a = port
        ld      hl,(BUF_PSG_ATT_PTR)
        ld      de,BUF_PSG_ATT_END
        ; fall through: ATT 用ポインタ書き戻しのため保存先を判別
        or      a
        push    hl
        sbc     hl,de
        pop     hl
        jr      nc,ep_att_skip
        ld      (hl),a
        inc     hl
        ld      (hl),b
        inc     hl
        ld      (BUF_PSG_ATT_PTR),hl
ep_att_skip:
        pop     bc
        pop     de
        pop     hl
        pop     af
        ret

stage_pv_common:
        or      a
        push    hl
        sbc     hl,de
        pop     hl
        jr      nc,ep_pre_skip
        ld      (hl),a
        inc     hl
        ld      (hl),b
        inc     hl
        ld      (BUF_PSG_PRE_PTR),hl
ep_pre_skip:
        pop     bc
        pop     de
        pop     hl
        pop     af
        ret

ep_direct:
        pop     af
        push    bc
        ld      b,0
        out     (c),e
        pop     bc
        ret

; ---- YM2151 へ 4 オペレータ同一値を書き込み: b = ベースレジスタ (0x40 系)、
;      c = 値、e = チャンネル (0-7)。reg = b + op*8 + ch (op = 0-3)
write_fm4:
        push    af
        push    bc
        push    de
        push    hl
        ld      h,c                     ; h = 値
        ld      l,0                     ; l = op * 8
wfm4_loop:
        ld      a,b
        add     a,l
        add     a,e                     ; a = レジスタ番号
        ld      c,h
        call    write_fm
        ld      a,l
        add     a,8
        ld      l,a
        cp      32
        jr      c,wfm4_loop
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret

; ---- DCSG トーン周期出力: IX = チャンネル、de = period (0-1023)
;      fine = 0x80|(ch<<5)|(p&0x0F)、coarse = (p>>4)&0x3F
write_period:
        push    af
        push    bc
        push    de
        push    hl
        ld      c,(ix+CH_PORT)
        ld      b,0
        ld      a,(ix+CH_DCSG)
        rrca
        rrca
        rrca                            ; a = ch<<5
        ld      l,a
        ; coarse: (d << 4) | (e >> 4) = (period >> 4) & 0x3F
        ld      a,d
        rlca
        rlca
        rlca
        rlca
        ld      d,a                     ; d = d << 4
        ld      a,e
        and     0xF0
        rrca
        rrca
        rrca
        rrca
        or      d
        ld      d,a                     ; d = coarse バイト
        ; fine: 0x80|(ch<<5)|(p & 0x0F)
        ld      a,e
        and     0x0F
        or      l
        or      0x80
        ld      e,a                     ; e = fine バイト
        call    emit_psg_pre
        ld      e,d
        call    emit_psg_pre
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret

; ---- ノイズ: 分周ヒント更新 + ノイズ制御レジスタ出力
play_noise:
        push    bc
        push    de
        push    hl
        ; hint: 音名で 3 段階 (c-d# -> 2 / e-f# -> 1 / g-b -> 0、オクターブ不問)。
pn_mod12:
        cp      12
        jr      c,pn_deg
        sub     12
        jr      pn_mod12
pn_deg:
        ld      e,a
        ld      d,0
        ld      hl,pn_rate_tbl
        add     hl,de
        ld      a,(hl)
        ld      (ix+CH_HINT),a
        call    apply_noise
        pop     hl
        pop     de
        pop     bc
        jp      write_att               ; チャンネル減衰 (CH_ATT) も出力する

; ---- 音名別ノイズ分周レートテーブル (c c# d d# = 2 / e f f# = 1 / g g# a a# b = 0)
pn_rate_tbl:
        db      2,2,2,2,1,1,1,0,0,0,0,0

; ---- BEEP: counter テーブル -> ベース値保存 + 8253 Ch.0 出力 (CTRL -> LSB -> MSB)
play_beep:
        push    bc
        push    de
        push    hl
        ld      l,a
        ld      h,0
        add     hl,hl
        ld      de,note_beep_tbl
        add     hl,de
        ld      e,(hl)
        inc     hl
        ld      d,(hl)                  ; de = counter (1-65535)
        ld      (ix+CH_BASEP),e         ; スイープ / PENV / D 用の基準値
        ld      (ix+CH_BASEP+1),d
        ex      de,hl                   ; hl = counter
        call    write_beep_counter
        ; ゲート = att < 15
        ld      a,(ix+CH_ATT)
        cp      15
        ld      a,1
        jr      c,pb_g
        xor     a
pb_g:
        call    write_beep_gate
        pop     hl
        pop     de
        pop     bc
        ret

; ---- 8253 Ch.0 カウンタ出力: hl = counter
write_beep_counter:
        push    af
        ld      a,(BUF_STAGE_MODE)
        or      a
        jr      nz,wbc_staged
        ld      a,0x36                  ; Ch.0 / LSB+MSB 書き込み / mode 3 (矩形波)
        ld      (BEEP_CTRL),a
        ld      a,l
        ld      (BEEP_CH0),a
        ld      a,h
        ld      (BEEP_CH0),a
        pop     af
        ret
wbc_staged:
        ld      a,l
        ld      (STAGE_BEEP_LO),a
        ld      a,h
        ld      (STAGE_BEEP_HI),a
        ld      a,(STAGE_BEEP_FLG)
        or      0x01
        ld      (STAGE_BEEP_FLG),a
        pop     af
        ret

; ---- BEEP ゲート出力: a = 0 or 1
write_beep_gate:
        push    af
        ld      a,(BUF_STAGE_MODE)
        or      a
        jr      nz,wbg_staged
        pop     af
        ld      (VSTAT),a
        ret
wbg_staged:
        pop     af
        ld      (STAGE_BEEP_GATE),a
        push    af
        ld      a,(STAGE_BEEP_FLG)
        or      0x02
        ld      (STAGE_BEEP_FLG),a
        pop     af
        ret

; ---- 減衰量出力: DCSG = attenuation レジスタ / BEEP = ゲート
write_att:
        push    af
        push    bc
        push    de
        bit     2,(ix+CH_FLAGS)         ; BEEP?
        jr      nz,wa_beep
        ld      a,(ix+CH_FLAGS)
        bit     3,a                     ; FM?
        jp      nz,wa_fm
        ld      a,(ix+CH_DCSG)
        cp      2                       ; トーン 3 トラック?
        jr      nz,wa_dcsg
        ld      a,(ix+CH_NOISE)
        or      a                       ; 統合モード中?
        jr      z,wa_dcsg
        ; 統合中: ノイズ減衰 = CH_ATT / トーン 3 減衰 = 15 (無音)
        ld      c,(ix+CH_PORT)
        ld      a,0xF0
        or      (ix+CH_ATT)
        ld      e,a
        call    emit_psg_att
        ld      e,0xDF                  ; 0x90|(2<<5)|15 = トーン 3 減衰 15 (無音)
        call    emit_psg_att
        jr      wa_done
wa_dcsg:
        ld      c,(ix+CH_PORT)
        ld      a,(ix+CH_DCSG)
        rrca
        rrca
        rrca                            ; a = ch<<5
        or      0x90
        or      (ix+CH_ATT)
        ld      e,a
        call    emit_psg_att
        jr      wa_done
wa_beep:
        ld      a,(ix+CH_ATT)
        cp      15
        ld      a,1
        jr      c,wa_b2
        xor     a
wa_b2:
        call    write_beep_gate
        jr      wa_done
wa_done:
        pop     de
        pop     bc
        pop     af
        ret

; ---- ノイズ制御レジスタ出力 (N1/N2): 0xE0 | (white << 2) | hint
apply_noise:
        push    af
        push    bc
        push    de
        ld      a,(ix+CH_NOISE)
        and     0x01
        add     a,a
        add     a,a                     ; white << 2
        or      0xE0
        or      (ix+CH_HINT)            ; 非連動分周ヒント (0-2)
        ld      e,a
        ld      c,(ix+CH_PORT)
        call    emit_psg_pre
        pop     de
        pop     bc
        pop     af
        ret

; ---- トーン 3 ノイズ統合モード反映 (P3/P6): CH_NOISE = 0 (解除) / 1 (periodic) / 2 (white)
apply_noise_integrate:
        push    af
        push    bc
        push    de
        ld      a,(ix+CH_NOISE)
        or      a
        jr      z,ani_off
        and     0x02                    ; flags bit1 = white (@IN2)
        add     a,a                     ; ノイズ制御レジスタの bit2 へ
        or      0xE3                    ; rate 3 = tone2 連動
        ld      e,a
        ld      c,(ix+CH_PORT)
        call    emit_psg_pre
        pop     de
        pop     bc
        pop     af
        ret
ani_off:
        ld      c,(ix+CH_PORT)
        ld      e,0xFF                  ; ノイズ減衰 15 (無音化)
        call    emit_psg_att
        call    write_att               ; トーン 3 減衰を通常出力へ戻す
        pop     de
        pop     bc
        pop     af
        ret

; ============================================================================
; FM 音源 (YM2151 / OPM) 出力 — C# TrackSequencer と同一動作
; ============================================================================

; ---- FM 減衰量出力 (write_att の FM 分岐): 音色 TL + 音量オフセットを 4 op へ出力する
;      v モード (CH_FMODE=0): オフセット = att * 8 (0-120) / @v モード (CH_FMODE=1): オフセット = 127 - @v (0-127)
;      TL = clamp(音色 TL[op] + オフセット, 0, 127) — OP ごとの音色 TL (変調度) を保持する
;      (フェーダー TL トリムは内蔵コア側では 0 固定 = C# GetFmTrim 既定値と等価)
;      write_att から jp で入るため、末尾は wa_done (write_att の pop + ret) へ戻る
wa_fm:
        ld      a,(ix+CH_FMODE)
        or      a
        jr      z,wa_fm_att
        ld      a,127
        sub     (ix+CH_FVOL)            ; a = 音量オフセット = 127 - @v
        jr      wa_fm_go
wa_fm_att:
        ld      a,(ix+CH_ATT)
        add     a,a
        add     a,a
        add     a,a                     ; a = 音量オフセット = att * 8
wa_fm_go:
        ld      d,a                     ; d = 音量オフセット (0-127)
        ld      a,(ix+CH_PORT)
        ld      e,a                     ; e = FM チャンネル (0-7)
        ld      a,(BUF_STAGE_MODE)
        or      a
        jr      z,wa_fm_slow
        ld      hl,(BUF_FM_PTR)
        ld      a,h
        cp      BUF_FM_SAFE_HI
        jr      c,wa_fm_fast
        jr      nz,wa_fm_slow
        ld      a,l
        cp      BUF_FM_SAFE_LO
        jr      nc,wa_fm_slow
wa_fm_fast:
        ; 4 OP 分の TL を BUF_FM_PTR へ直接展開 (write_fm 4回呼び出しを省略)
        ld      a,0x60
        add     a,e
        ld      (hl),a
        inc     hl
        ld      a,(ix+CH_TL)
        add     a,d
        cp      0x80
        jr      c,waf_ok1
        ld      a,127
waf_ok1:
        ld      (hl),a
        inc     hl
        ld      a,0x70                  ; OP2 (C1) -> +10h
        add     a,e
        ld      (hl),a
        inc     hl
        ld      a,(ix+CH_TL+1)
        add     a,d
        cp      0x80
        jr      c,waf_ok2
        ld      a,127
waf_ok2:
        ld      (hl),a
        inc     hl
        ld      a,0x68                  ; OP3 (M2) -> +08h
        add     a,e
        ld      (hl),a
        inc     hl
        ld      a,(ix+CH_TL+2)
        add     a,d
        cp      0x80
        jr      c,waf_ok3
        ld      a,127
waf_ok3:
        ld      (hl),a
        inc     hl
        ld      a,0x78                  ; OP4 (C2) -> +18h
        add     a,e
        ld      (hl),a
        inc     hl
        ld      a,(ix+CH_TL+3)
        add     a,d
        cp      0x80
        jr      c,waf_ok4
        ld      a,127
waf_ok4:
        ld      (hl),a
        inc     hl
        ld      (BUF_FM_PTR),hl
        jp      wa_done
wa_fm_slow:
        ; TL = clamp(音色 TL[op] + オフセット, 0, 127) を各 OP へ (reg = 0x60 + op*8 + ch)
        ; (音色 TL ≤ 127 + オフセット ≤ 127 = 最大 254 のため加算でキャリーは出ない)
        ld      a,(ix+CH_TL)
        add     a,d
        cp      0x80
        jr      c,wa_fm1
        ld      a,127
wa_fm1:
        ld      c,a
        ld      a,0x60
        add     a,e
        call    write_fm
        ld      a,(ix+CH_TL+1)
        add     a,d
        cp      0x80
        jr      c,wa_fm2
        ld      a,127
wa_fm2:
        ld      c,a
        ld      a,0x70                  ; OP2 (C1) -> OPM レジスタ +10h (0x70)
        add     a,e
        call    write_fm
        ld      a,(ix+CH_TL+2)
        add     a,d
        cp      0x80
        jr      c,wa_fm3
        ld      a,127
wa_fm3:
        ld      c,a
        ld      a,0x68                  ; OP3 (M2) -> OPM レジスタ +08h (0x68)
        add     a,e
        call    write_fm
        ld      a,(ix+CH_TL+3)
        add     a,d
        cp      0x80
        jr      c,wa_fm4
        ld      a,127
wa_fm4:
        ld      c,a
        ld      a,0x78
        add     a,e
        call    write_fm
        jp      wa_done

; ---- FM 用 total 計算: hl = CH_BASEP + (DETUNE + PENV値 + SWEEP累積)
;      C# ApplyPitchFrame の total と同一 (play_fm / pitch_frame から使用)
fm_calc_total:
        push    bc
        push    de
        ld      a,(ix+CH_BASEP)
        ld      l,a
        ld      a,(ix+CH_BASEP+1)
        ld      h,a
        ld      e,(ix+CH_DETUNE)
        ld      d,(ix+CH_DETUNE+1)
        ld      a,(ix+CH_PVAL)
        add     a,e
        ld      e,a
        ld      a,(ix+CH_PVAL+1)
        adc     a,d
        ld      d,a                     ; de = detune + pval
        ld      c,(ix+CH_PITCH)
        ld      b,(ix+CH_PITCH+1)
        add     hl,bc                   ; + スイープ累積
        add     hl,de                   ; + detune + pval
        pop     de
        pop     bc
        ret

; ---- FM ピッチ出力: hl = total (符号付き 16bit、C4 = 0 / 1 セミトーン = 64)
;      -> KC (0x28+ch) / KF (0x30+ch)。C# ApplyPitchFrame の FM 分岐と同一:
;      semitones = total >> 6 (算術)、fraction = total & 63、
;      octave = 4 + floor(semitones / 12) (0 / 7 にクランプ、クランプ時 KF は 0 / 63)
fm_pitch_emit:
        bit     7,h
        jr      nz,fpe_neg
        ; total >= 0: total >= 0x0C00 (h >= 12) -> octave >= 8 クランプ
        ld      a,h
        cp      12
        jr      nc,fpe_hi
        jr      fpe_calc
fpe_neg:
        ; total < 0: total < 0xF400 (h < 0xF4) -> octave < 0 クランプ
        ld      a,h
        cp      0xF4
        jr      c,fpe_lo
fpe_calc:
        ld      a,l
        and     0x3F
        ld      c,a                     ; c = KF (0..63)
        add     hl,hl
        add     hl,hl                   ; h = semitones (-48..+47)
        ld      a,h
        add     a,48                    ; index = 0..95
        ld      e,a
        ld      d,0
        ld      hl,fm_kc_tbl
        add     hl,de
        ld      b,(hl)                  ; b = KC
        jr      fpe_emit
fpe_hi:
        ld      b,0x7E                  ; octave 7 / note code 11 (= 14)
        ld      c,63
        jr      fpe_emit
fpe_lo:
        ld      b,0x00
        ld      c,0
fpe_emit:
        ld      a,(BUF_STAGE_MODE)
        or      a
        jr      z,fpe_slow
        ld      hl,(BUF_FM_PTR)
        ld      a,h
        cp      BUF_FM_SAFE_HI
        jr      c,fpe_fast
        jr      nz,fpe_slow
        ld      a,l
        cp      BUF_FM_SAFE_LO
        jr      nc,fpe_slow
fpe_fast:
        ld      a,(ix+CH_PORT)
        ld      e,a
        add     a,0x28                  ; KC
        ld      (hl),a
        inc     hl
        ld      (hl),b
        inc     hl
        ld      a,e
        add     a,0x30                  ; KF
        ld      (hl),a
        inc     hl
        ld      (hl),c
        inc     hl
        ld      (BUF_FM_PTR),hl
        ret
fpe_slow:
        push    bc                      ; b = KC / c = KF 退避
        ld      a,(ix+CH_PORT)
        add     a,0x28
        ld      c,b
        call    write_fm                ; KC 出力
        pop     bc
        ld      a,(ix+CH_PORT)
        add     a,0x30
        call    write_fm                ; KF 出力
        ret

; ---- OPM KC テーブル (semitone = -48..+47 -> octave 0..7 x note code 0..14)
fm_kc_tbl:
        db      0x00,0x01,0x02,0x04,0x05,0x06,0x08,0x09,0x0A,0x0C,0x0D,0x0E
        db      0x10,0x11,0x12,0x14,0x15,0x16,0x18,0x19,0x1A,0x1C,0x1D,0x1E
        db      0x20,0x21,0x22,0x24,0x25,0x26,0x28,0x29,0x2A,0x2C,0x2D,0x2E
        db      0x30,0x31,0x32,0x34,0x35,0x36,0x38,0x39,0x3A,0x3C,0x3D,0x3E
        db      0x40,0x41,0x42,0x44,0x45,0x46,0x48,0x49,0x4A,0x4C,0x4D,0x4E
        db      0x50,0x51,0x52,0x54,0x55,0x56,0x58,0x59,0x5A,0x5C,0x5D,0x5E
        db      0x60,0x61,0x62,0x64,0x65,0x66,0x68,0x69,0x6A,0x6C,0x6D,0x6E
        db      0x70,0x71,0x72,0x74,0x75,0x76,0x78,0x79,0x7A,0x7C,0x7D,0x7E

; ---- @FM 音色 (46 パラメータ) を OPM レジスタへ展開 (IY + ステージング直書きで高速化)
;      a = 音色番号、IX = チャンネル。全レジスタ保護
apply_fm_tone:
        push    af
        push    bc
        push    de
        push    hl
        push    iy
        ld      e,a                     ; e = tone index
        ld      a,(BUF_STAGE_MODE)
        or      a
        jp      z,aft_slow_path
        ld      hl,(BUF_FM_PTR)
        ld      a,h
        cp      BUF_FM_SAFE_HI
        jr      c,aft_chk_cache
        jp      nz,aft_slow_path
        ld      a,l
        cp      BUF_FM_SAFE_LO
        jp      nc,aft_slow_path
aft_chk_cache:
        ld      a,e
        cp      FM_CACHE_MAX
        jp      nc,aft_slow_path
        ; --- キャッシュ参照 (@0..@7) ---
        ld      d,0
        ld      hl,FM_CACHE_FLG
        add     hl,de
        ld      a,(hl)
        or      a
        jr      nz,aft_cache_hit
        call    aft_build_cache         ; hl = cache entry ptr
        jr      aft_emit_cached
aft_cache_hit:
        ld      a,e
        add     a,a
        add     a,a
        add     a,a
        add     a,a
        add     a,a                     ; e * 32 (e < 8 なので 8bit に収まる)
        ld      c,a
        ld      b,0
        ld      hl,FM_CACHE_DATA
        add     hl,bc
aft_emit_cached:
        ; hl = cache[0]: ALGFB(1), TL0-3(4), OP0-3 regs(24)
        ld      c,(hl)
        inc     hl
        ld      (ix+CH_ALGFB),c
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_TL),a
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_TL+1),a
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_TL+2),a
        ld      a,(hl)
        inc     hl
        ld      (ix+CH_TL+3),a
        push    hl                      ; save cache[5] (OP0 reg0 ptr)
        ld      hl,(BUF_FM_PTR)
        ld      a,(ix+CH_PORT)
        ld      b,a                     ; b = ch (0-7)
        add     a,0x20
        ld      (hl),a
        inc     hl
        ld      a,(ix+CH_PAN)
        rrca
        rrca                            ; PAN << 6
        or      c
        ld      (hl),a
        inc     hl
        pop     de                      ; de = cache OP0, hl = BUF_FM_PTR, b = ch
        ; OP1 (slot 0)
        ld      a,0x40
        add     a,b
        ld      c,a
        call    aft_emit_op6
        ; OP2 (slot 16)
        ld      a,0x50
        add     a,b
        ld      c,a
        call    aft_emit_op6
        ; OP3 (slot 8)
        ld      a,0x48
        add     a,b
        ld      c,a
        call    aft_emit_op6
        ; OP4 (slot 24)
        ld      a,0x58
        add     a,b
        ld      c,a
        call    aft_emit_op6
        ld      (BUF_FM_PTR),hl
        jp      aft_finish

; ---- 6 レジスタペア (0x40/0x60/0x80/0xA0/0xC0/0xE0 + slot_ch) を高速直書き
;      in: hl = BUF_FM_PTR, de = cache OP bytes ptr, c = 0x40 + slot + ch
aft_emit_op6:
        ld      (hl),c                  ; 0x40
        inc     hl
        ld      a,(de)
        inc     de
        ld      (hl),a
        inc     hl
        ld      a,c
        add     a,0x20
        ld      c,a                     ; 0x60
        ld      (hl),c
        inc     hl
        ld      a,(de)
        inc     de
        ld      (hl),a
        inc     hl
        ld      a,c
        add     a,0x20
        ld      c,a                     ; 0x80
        ld      (hl),c
        inc     hl
        ld      a,(de)
        inc     de
        ld      (hl),a
        inc     hl
        ld      a,c
        add     a,0x20
        ld      c,a                     ; 0xA0
        ld      (hl),c
        inc     hl
        ld      a,(de)
        inc     de
        ld      (hl),a
        inc     hl
        ld      a,c
        add     a,0x20
        ld      c,a                     ; 0xC0
        ld      (hl),c
        inc     hl
        ld      a,(de)
        inc     de
        ld      (hl),a
        inc     hl
        ld      a,c
        add     a,0x20
        ld      c,a                     ; 0xE0
        ld      (hl),c
        inc     hl
        ld      a,(de)
        inc     de
        ld      (hl),a
        inc     hl
        ret

; ---- FM 音色キャッシュ初回構築: e = 音色番号 (0..7), hl = &FM_CACHE_FLG[e] -> hl = cache ptr
aft_build_cache:
        ld      (hl),1
        push    de                      ; save tone index
        call    fmtone_addr             ; hl = raw[0]
        ld      a,(hl)
        and     0x07
        ld      c,a
        inc     hl
        ld      a,(hl)
        and     0x07
        add     a,a
        add     a,a
        add     a,a
        or      c
        ld      b,a                     ; b = (FB << 3) | ALG
        inc     hl                      ; hl = raw[2] (OP1 先頭)
        push    hl
        pop     iy                      ; iy = raw OP1
        pop     de                      ; e = tone (0..7)
        ld      a,e
        add     a,a
        add     a,a
        add     a,a
        add     a,a
        add     a,a                     ; e * 32
        ld      e,a
        ld      d,0
        ld      hl,FM_CACHE_DATA
        add     hl,de
        push    hl                      ; [ret_ptr] cache entry 先頭
        ld      (hl),b                  ; cache[0] = ALGFB
        inc     hl
        ld      a,(iy+5)                ; OP1 TL
        and     0x7F
        ld      (hl),a
        inc     hl
        ld      a,(iy+16)               ; OP2 TL
        and     0x7F
        ld      (hl),a
        inc     hl
        ld      a,(iy+27)               ; OP3 TL
        and     0x7F
        ld      (hl),a
        inc     hl
        ld      a,(iy+38)               ; OP4 TL
        and     0x7F
        ld      (hl),a
        inc     hl
        ld      b,4                     ; 4 OP 分を変換保存
abc_op_loop:
        ; 0x40: (AME << 7) | (DT1 << 4) | MUL
        ld      a,(iy+10)
        rrca
        and     0x80
        ld      c,a
        ld      a,(iy+8)
        and     0x07
        rlca
        rlca
        rlca
        rlca
        or      c
        ld      c,a
        ld      a,(iy+7)
        and     0x0F
        or      c
        ld      (hl),a
        inc     hl
        ; 0x60: TL
        ld      a,(iy+5)
        and     0x7F
        ld      (hl),a
        inc     hl
        ; 0x80: (KS << 6) | AR
        ld      a,(iy+6)
        rrca
        rrca
        and     0xC0
        ld      c,a
        ld      a,(iy+0)
        and     0x1F
        or      c
        ld      (hl),a
        inc     hl
        ; 0xA0: D1R
        ld      a,(iy+1)
        and     0x1F
        ld      (hl),a
        inc     hl
        ; 0xC0: (DT2 << 6) | D2R
        ld      a,(iy+9)
        rrca
        rrca
        and     0xC0
        ld      c,a
        ld      a,(iy+2)
        and     0x1F
        or      c
        ld      (hl),a
        inc     hl
        ; 0xE0: (D1L << 4) | RR
        ld      a,(iy+4)
        rlca
        rlca
        rlca
        rlca
        and     0xF0
        ld      c,a
        ld      a,(iy+3)
        and     0x0F
        or      c
        ld      (hl),a
        inc     hl
        ld      de,11
        add     iy,de
        dec     b
        jp      nz,abc_op_loop
        pop     hl                      ; cache entry 先頭
        ret

aft_slow_path:
        call    fmtone_addr             ; hl = 音色データ先頭 (p[0])
        ld      a,(ix+CH_PORT)
        ld      d,a                     ; d = FM チャンネル (0-7)
        ; reg 0x20+ch = (PAN << 6) | (FB << 3) | ALG   <- p1, p0
        ld      a,(hl)
        and     0x07
        ld      c,a
        inc     hl
        ld      a,(hl)
        and     0x07
        add     a,a
        add     a,a
        add     a,a
        or      c                       ; a = (FB << 3) | ALG
        ld      c,a
        ld      (ix+CH_ALGFB),a         ; ALG/FB 保存 (pan 変更時の再合成用)
        ld      a,(ix+CH_PAN)
        rrca
        rrca                            ; a = PAN << 6
        or      c
        ld      c,a
        ld      a,0x20
        add     a,d
        call    write_fm
        inc     hl                      ; hl = p[2] (OP1 先頭)
        push    hl
        pop     iy                      ; iy = OP パラメータ先頭
        ; 非ステージ時 / キュー残量少 / @8以降は汎用 write_fm 経路へ
        jr      aft_fallback_path

aft_fallback_path:
        ; 非ステージ時 / キュー残量少時の汎用 write_fm 経路
        ld      e,0
aft_fb_op:
        push    hl
        ld      hl,aft_slot_tbl
        ld      c,e
        ld      b,0
        add     hl,bc
        ld      a,(hl)
        add     a,d
        ld      b,a
        pop     hl
        ld      a,(iy+10)
        rrca
        and     0x80
        ld      c,a
        ld      a,(iy+8)
        and     0x07
        rlca
        rlca
        rlca
        rlca
        or      c
        ld      c,a
        ld      a,(iy+7)
        and     0x0F
        or      c
        ld      c,a
        ld      a,0x40
        add     a,b
        call    write_fm
        ld      a,(iy+5)
        and     0x7F
        ld      c,a
        ld      a,0x60
        add     a,b
        call    write_fm
        push    hl
        ld      hl,TMP_CH_TL
        ld      a,l
        add     a,e
        ld      l,a
        jr      nc,aft_fbtl_nc
        inc     h
aft_fbtl_nc:
        ld      (hl),c
        pop     hl
        ld      a,(iy+6)
        rrca
        rrca
        and     0xC0
        ld      c,a
        ld      a,(iy+0)
        and     0x1F
        or      c
        ld      c,a
        ld      a,0x80
        add     a,b
        call    write_fm
        ld      a,(iy+1)
        and     0x1F
        ld      c,a
        ld      a,0xA0
        add     a,b
        call    write_fm
        ld      a,(iy+9)
        rrca
        rrca
        and     0xC0
        ld      c,a
        ld      a,(iy+2)
        and     0x1F
        or      c
        ld      c,a
        ld      a,0xC0
        add     a,b
        call    write_fm
        ld      a,(iy+4)
        rlca
        rlca
        rlca
        rlca
        and     0xF0
        ld      c,a
        ld      a,(iy+3)
        and     0x0F
        or      c
        ld      c,a
        ld      a,0xE0
        add     a,b
        call    write_fm
        ld      bc,11
        add     iy,bc
        inc     e
        ld      a,e
        cp      4
        jp      c,aft_fb_op
        ld      a,(TMP_CH_TL)
        ld      (ix+CH_TL),a
        ld      a,(TMP_CH_TL+1)
        ld      (ix+CH_TL+1),a
        ld      a,(TMP_CH_TL+2)
        ld      (ix+CH_TL+2),a
        ld      a,(TMP_CH_TL+3)
        ld      (ix+CH_TL+3),a

aft_finish:
        pop     iy
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret

aft_slot_tbl:
        db      0, 16, 8, 24

; ---- FM 音色テーブルのエントリアドレス: e = 音色番号 -> hl = 絶対アドレス
fmtone_addr:
        push    de
        ld      l,e
        ld      h,0
        add     hl,hl                   ; 2e
        push    hl
        add     hl,hl                   ; 4e
        push    hl
        add     hl,hl                   ; 8e
        push    hl
        add     hl,hl                   ; 16e
        add     hl,hl                   ; 32e
        pop     de                      ; de = 8e
        add     hl,de                   ; 40e
        pop     de                      ; de = 4e
        add     hl,de                   ; 44e
        pop     de                      ; de = 2e
        add     hl,de                   ; 46e
        ld      de,(CB_FM)
        add     hl,de
        pop     de
        ret

; ============================================================================
; エンベロープ / ピッチ進行 (C# TrackSequencer.ApplyVolumeFrame 系と同一動作)
; ============================================================================

; ---- 音量エンベロープエントリアドレス: e = 番号 -> hl = エントリ先頭
;      エントリ: [len(1) loop(1) release(1) values...]。番号はエントリ数-1 にクランプ
venv_addr:
        ld      hl,(CB_VENV)
        ld      a,(CB_VCNT)
        or      a
        ret     z                       ; テーブル無し (呼び出し側で除外済み)
        dec     a
        ld      b,a                     ; b = count-1 (最大インデックス)
        ld      a,e
        cp      b
        jr      c,va_go
        ld      a,b
va_go:
        ld      e,a
        or      a
        ret     z
va_walk:
        ld      c,(hl)                  ; c = len
        ld      b,0
        inc     bc
        inc     bc
        inc     bc                      ; bc = 3 + len
        add     hl,bc
        dec     e
        jr      nz,va_walk
        ret

; ---- ピッチエンベロープエントリアドレス: e = 番号 -> hl = エントリ先頭
;      エントリ: [len(1) loop(1) values(2B x len)]
penv_addr:
        ld      hl,(CB_PENV)
        ld      a,(CB_PCNT)
        or      a
        ret     z
        dec     a
        ld      b,a
        ld      a,e
        cp      b
        jr      c,pa_go
        ld      a,b
pa_go:
        ld      e,a
        or      a
        ret     z
pa_walk:
        ld      c,(hl)                  ; c = len
        ld      b,0
        add     hl,bc
        add     hl,bc                   ; + len*2
        inc     hl
        inc     hl                      ; + 2
        dec     e
        jr      nz,pa_walk
        ret
; ---- 音量エンベロープ 1 フレーム進行 (IX = チャンネル)
venv_frame:
        ld      a,(ix+CH_VENV)
        cp      0xFF
        ret     z
        push    af
        push    bc
        push    de
        push    hl
        ld      e,a
        call    venv_addr
        ld      c,(hl)                  ; c = len
        inc     hl
        ld      b,(hl)                  ; b = loop
        inc     hl
        ld      e,(hl)                  ; e = release (entry+2 を事前保持し 2 回目 venv_addr を省略)
        inc     hl                      ; hl = values 先頭 (entry+3)
        ld      a,c
        or      a
        jr      nz,vf_have
        ; 空エンベロープ: 無音固定 (C# ApplyVolumeFrame 相当)
        ld      a,15
        ld      (ix+CH_ATT),a
        call    write_att
        jr      vf_exit
vf_have:
        ; ノート発音中 / リリース中以外はエンベロープを進めず音量も書き換えない
        ; (TS TrackSequencer.applyVolumeFrame と同一。ノート外でエンベロープ値を
        ;  書き出すと、休符なのに音が出てしまうため)
        ld      a,(ix+CH_VREL)
        or      a
        jr      nz,vf_write             ; リリース中は通常どおり書き換え
        ld      a,(ix+CH_GATE)
        or      (ix+CH_GATE+1)
        jr      z,vf_exit               ; ノート外 (非リリース) は何もしない
vf_write:
        ; att = 15 - values[min(pos, len-1)]
        push    de                      ; [rel] release(e) 退避
        ld      a,(ix+CH_VPOS)
        cp      c
        jr      c,vf_pos
        ld      a,c
        dec     a
vf_pos:
        ld      d,0
        ld      e,a
        add     hl,de                   ; values + pos
        ld      a,15
        sub     (hl)
        ld      (ix+CH_ATT),a
        call    write_att
        pop     de                      ; [rel] e = release
        ; 進行: リリース中は末尾ホールド / ノート中のみループ付き前進
        ld      a,(ix+CH_VREL)
        or      a
        jr      nz,vf_rel
        ld      a,(ix+CH_LEN)
        or      (ix+CH_LEN+1)
        jr      z,vf_exit               ; ノート外は位置を進めない
        ld      a,(ix+CH_GATE)
        or      (ix+CH_GATE+1)
        jr      z,vf_exit
        ; ノート中のループ終端 = リリース位置 (有効時) / 末尾
        ; リリース区間 (> 以降) はノートオフ後のみ再生する
        ld      a,e
        cp      c
        jr      nc,vf_le                ; release >= len (255 含む) -> 終端 = len
        ld      c,a                     ; 終端 = release
vf_le:
        ld      a,(ix+CH_VPOS)
        inc     a
        cp      c
        jr      c,vf_set                ; pos < 終端-1 -> 前進
        ld      a,b                     ; pos >= 終端-1 -> ループ判定
        cp      c
        jr      nc,vf_exit              ; loop >= 終端 (255 含む) -> ホールド
vf_set:
        ld      (ix+CH_VPOS),a
        jr      vf_exit
vf_rel:
        ld      a,(ix+CH_VPOS)
        inc     a
        cp      c
        jr      nc,vf_exit              ; リリース末尾でホールド
        ld      (ix+CH_VPOS),a
vf_exit:
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret


; ---- ピッチエンベロープ 1 フレーム進行 (IX = チャンネル、ノート状態に依存せず常時進行)
penv_frame:
        ld      a,(ix+CH_PENV)
        cp      0xFF
        ret     z
        push    af
        push    bc
        push    de
        push    hl
        ld      e,a
        call    penv_addr
        ld      c,(hl)                  ; c = len
        inc     hl
        ld      b,(hl)                  ; b = loop
        ld      a,c
        or      a
        jr      nz,pf2_have
        xor     a
        ld      (ix+CH_PVAL),a
        ld      (ix+CH_PVAL+1),a
        jr      pf2_exit
pf2_have:
        ; pval = values[min(pos, len-1)] (符号付き 16bit)
        ld      a,(ix+CH_PPOS)
        cp      c
        jr      c,pf2_pos
        ld      a,c
        dec     a
pf2_pos:
        ld      d,0
        ld      e,a
        add     hl,de
        add     hl,de                   ; entry+1+pos*2
        inc     hl                      ; entry+2+pos*2
        ld      e,(hl)
        inc     hl
        ld      d,(hl)
        ld      a,e
        cp      (ix+CH_PVAL)
        jr      nz,pf2_changed
        ld      a,d
        cp      (ix+CH_PVAL+1)
        jr      z,pf2_nochg
pf2_changed:
        ld      (ix+CH_PVAL),e
        ld      (ix+CH_PVAL+1),d
        ld      (ix+CH_PDIRTY),1
pf2_nochg:
        ; 進行 (常にループ付き前進)
        ld      a,(ix+CH_PPOS)
        inc     a
        cp      c
        jr      c,pf2_set
        ld      a,b
        cp      c
        jr      nc,pf2_exit
pf2_set:
        ld      (ix+CH_PPOS),a
pf2_exit:
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret


; ---- スイープ / ディチューン / PENV を音源レジスタへ反映 (IX = チャンネル)
;      pitchUp = detune + pval + スイープ累積 (C# ApplyPitchFrame と同一。+ = 音程上昇)
pitch_frame:
        ; ノート発音中のみ
        ld      a,(ix+CH_GATE)
        or      (ix+CH_GATE+1)
        ret     z
        ld      a,(ix+CH_FLAGS)
        and     0x03
        ret     nz                      ; ノイズ (bit1) はピッチ適用外
        ; スイープ無効かつ PENV / DETUNE に変化がないフレームは完全にスキップ
        ld      a,(ix+CH_SWEEP)
        or      (ix+CH_PDIRTY)
        ret     z
        ld      (ix+CH_PDIRTY),0
        push    bc
        push    de
        push    hl
        ; de = detune + pval (符号付き 16bit 加算)
        ld      e,(ix+CH_DETUNE)
        ld      d,(ix+CH_DETUNE+1)
        ld      a,(ix+CH_PVAL)
        add     a,e
        ld      e,a
        ld      a,(ix+CH_PVAL+1)
        adc     a,d
        ld      d,a
        ; スイープ累積 (CH_PITCH) を 1 フレーム分進める
        ld      a,(ix+CH_PITCH)
        ld      l,a
        ld      a,(ix+CH_PITCH+1)
        ld      h,a
        ld      a,(ix+CH_SWEEP)
        or      a
        jr      z,pc_nosw
        bit     7,a
        jr      nz,pc_swneg
        ; 正: 累積 += sweep
        ld      c,a
        ld      b,0
        add     hl,bc
        jr      pc_swst
pc_swneg:
        ; 負: 累積 -= |sweep| (2 の補数で絶対値)
        neg
        ld      c,a
        ld      b,0
        or      a
        sbc     hl,bc
pc_swst:
        ld      a,l
        ld      (ix+CH_PITCH),a
        ld      a,h
        ld      (ix+CH_PITCH+1),a
pc_nosw:
        add     hl,de                   ; hl = detune + pval + 累積
        ex      de,hl                   ; de = pitchUp
        bit     2,(ix+CH_FLAGS)
        jr      nz,pc_beep
        ld      a,(ix+CH_FLAGS)
        bit     3,a
        jr      nz,pc_fm
        ; DCSG tone: period = base - pitchUp (0-1023 にクランプ)
        ld      a,(ix+CH_BASEP)
        ld      l,a
        ld      a,(ix+CH_BASEP+1)
        ld      h,a
        or      a
        sbc     hl,de
        bit     7,h
        jr      z,pc_hi
        ld      hl,0                    ; 負 -> 0
        jr      pc_emit
pc_hi:
        ld      a,h
        cp      4
        jr      c,pc_emit               ; h <= 3 (= 0-1023) はそのまま
        ld      hl,1023
pc_emit:
        ex      de,hl                   ; de = period
        call    write_period
        jr      pc_exit
pc_beep:
        ; BEEP: counter = base + pitchUp (1-65535 にクランプ)
        ld      a,(ix+CH_BASEP)
        ld      l,a
        ld      a,(ix+CH_BASEP+1)
        ld      h,a
        add     hl,de
        bit     7,h
        jr      z,pc_bhi
        ld      hl,1                    ; 負 -> 1
        jr      pc_bemit
pc_bhi:
        ; 正の 16bit はすべて 65535 以下 (0 のみ 1 へ補正)
        ld      a,l
        or      a
        jr      nz,pc_bemit
        inc     hl                      ; 0 -> 1
pc_bemit:
        call    write_beep_counter
        jr      pc_exit
pc_fm:
        ; total = base + pitchUp (符号付き 16bit) -> KC / KF (C# ApplyPitchFrame FM 分岐と同一)
        ld      a,(ix+CH_BASEP)
        ld      l,a
        ld      a,(ix+CH_BASEP+1)
        ld      h,a
        add     hl,de
        call    fm_pitch_emit
pc_exit:
        pop     hl
        pop     de
        pop     bc
        ret


; ---- キーオフ処理 (C# TrackSequencer.KeyOff 相当): IX = チャンネル
;      venv 有効ならリリース区間の先頭へ移行、それ以外は無音へ
do_keyoff:
        push    af
        push    bc
        push    de
        push    hl
        xor     a
        ld      (ix+CH_PITCH),a         ; スイープ累積リセット
        ld      (ix+CH_PITCH+1),a
        ld      a,(ix+CH_FLAGS)
        bit     3,a                     ; FM?
        jr      z,dk_nofm
        ; Key Off: slot bits を 0 にしたチャンネル指定 (C# KeyOff 相当)
        ld      a,(ix+CH_PORT)
        ld      c,a
        ld      a,0x08
        call    write_fm
dk_nofm:
        ld      a,(ix+CH_VENV)
        cp      0xFF
        jr      z,dk_flat
        ld      e,a
        call    venv_addr
        ld      c,(hl)                  ; c = len
        inc     hl
        inc     hl
        ld      a,c
        or      a
        jr      z,dk_flat               ; 空エンベロープ -> リリース不可
        ld      a,(hl)                  ; a = release
        cp      c
        jr      nc,dk_flat              ; release >= len (255 含む) -> リリースなし
        ld      (ix+CH_VREL),1
        ld      (ix+CH_VPOS),a
        ld      d,0
        ld      e,a
        add     hl,de                   ; entry+2+release
        ld      a,15
        sub     (hl)
        ld      (ix+CH_ATT),a
        call    write_att
        jr      dk_exit
dk_flat:
        ld      a,15
        ld      (ix+CH_ATT),a
        call    write_att
dk_exit:
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret


; ---- トラック終了 / 停止処理 (IX = チャンネル)
;      リリース再始動は行わず無音へ固定する。
;      (終了後は演奏フレームが進まないため do_keyoff を使うと
;       リリース先頭の音量へ巻き戻り、曲終了直後に音量が復帰して持ち越される)
;      ※ do_stop (全チャンネル消音して演奏停止) とは別処理
end_silence:
        push    af
        push    bc
        push    de
        push    hl
        xor     a
        ld      (ix+CH_PITCH),a         ; スイープ累積リセット
        ld      (ix+CH_PITCH+1),a
        ld      a,(ix+CH_FLAGS)
        bit     3,a                     ; FM?
        jr      z,es_nofm
        ; Key Off: slot bits を 0 にしたチャンネル指定
        ld      a,(ix+CH_PORT)
        ld      c,a
        ld      a,0x08
        call    write_fm
es_nofm:
        ld      a,15
        ld      (ix+CH_ATT),a
        call    write_att
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret




; ============================================================================
; 初期化
; ============================================================================
; ---- ワーククリア (CB_STATUS+1 .. ループスタック末尾)
; ---- CB_STATUS は Player 設定済みの L ループビット (bit1) を保持するためクリアしない
init_work:
        ; CB_STATUS+1 .. CH_BLOCKS-1 (0xB001-0xB05F) をクリア
        ld      hl,CB_STATUS+1
        ld      de,CB_STATUS+2
        ld      bc,CH_BLOCKS-CB_STATUS-2
        ld      (hl),0
        ldir
        ; BUF_STAGE_MODE .. BUF_STAGE_END-1 (0xB4A0-0xB4DF, FM_CACHE_FLG 含む) をクリア
        ld      hl,BUF_STAGE_MODE
        ld      de,BUF_STAGE_MODE+1
        ld      bc,BUF_STAGE_END-BUF_STAGE_MODE-1
        ld      (hl),0
        ldir
        ; (CH_BLOCKS は続く init_ch_regs で全必要フィールドを初期化するため 1088B LDIR を省略)
        ret

; ---- 音源初期化 (PSG x2 全消音 + BEEP ゲート OFF。FM は init_ch_regs で初期化)
init_sound:
        ld      bc,0x00F2
        call    mute_psg
        ld      bc,0x00F3
        call    mute_psg
        xor     a
        ld      (VSTAT),a               ; BEEP ゲート OFF
        ret

mute_psg:
        ld      e,0x9F                  ; ch0 attenuation 15
        out     (c),e
        ld      e,0xBF                  ; ch1
        out     (c),e
        ld      e,0xDF                  ; ch2
        out     (c),e
        ld      e,0xFF                  ; noise
        out     (c),e
        ret

; ---- チャンネルワーク初期化: a = トラック番号、IX = チャンネルブロック
init_ch_regs:
        push    af
        push    bc
        push    de
        push    hl
        ld      e,a                     ; e = トラック番号
        xor     a
        ld      (ix+CH_LEN),a
        ld      (ix+CH_LEN+1),a
        ld      (ix+CH_GATE),a
        ld      (ix+CH_GATE+1),a
        ld      (ix+CH_NOTE),a
        ld      (ix+CH_TRANS),a
        ld      (ix+CH_LDEPTH),a
        ld      (ix+CH_FLAGS),a
        ld      (ix+CH_NOISE),a         ; N1/N2 以外は統合解除 (P3/P6 初期値 = @IN0)
        ld      (ix+CH_HINT),a
        ld      (ix+CH_VPOS),a
        ld      (ix+CH_VREL),a
        ld      (ix+CH_PPOS),a
        ld      (ix+CH_PVAL),a
        ld      (ix+CH_PVAL+1),a
        ld      (ix+CH_SWEEP),a
        ld      (ix+CH_DETUNE),a
        ld      (ix+CH_DETUNE+1),a
        ld      (ix+CH_PITCH),a
        ld      (ix+CH_PITCH+1),a
        ld      (ix+CH_BASEP),a
        ld      (ix+CH_BASEP+1),a
        ld      (ix+CH_TONE),a
        ld      (ix+CH_ALGFB),a
        ld      (ix+CH_FMODE),a         ; 初期モード: v (オフセット = att * 8)
        ld      (ix+CH_TL),a            ; 音色 TL 初期値 (音色未指定 = 全 OP 0)
        ld      (ix+CH_TL+1),a
        ld      (ix+CH_TL+2),a
        ld      (ix+CH_TL+3),a
        ld      (ix+CH_PDIRTY),a
        ld      (ix+CH_ATT),15
        ld      (ix+CH_VOLUME),15
        ld      (ix+CH_VENV),0xFF       ; エンベロープ未使用
        ld      (ix+CH_PENV),0xFF
        ld      (ix+CH_PAN),3           ; 初期定位: 左右出力 (p3 相当)
        ld      (ix+CH_FVOL),127        ; @v 音量初期値 (最大音量)
        ld      a,e
        cp      3                       ; a = トラック番号
        jr      c,icr_psg1              ; 0-2
        jr      z,icr_n1                ; 3
        cp      7
        jr      c,icr_psg2              ; 4-6
        jr      z,icr_n2                ; 7
        cp      8
        jr      z,icr_beep              ; 8
        ; 9-16: FM (OPM ch = トラック番号 - 9)
        sub     9
        ld      (ix+CH_PORT),a          ; FM チャンネル番号 (0-7)
        ld      (ix+CH_DCSG),0
        ld      (ix+CH_FLAGS),8         ; bit3 = FM
        ; C# TrackSequencer.Reset (KeyOff) 相当の初期レジスタ直接出力:
        ; TL = att(15) * 8 = 120 を 4 op へ + Key Off レジスタ (0x08 = ch)
        ld      e,a                     ; e = ch (0-7)
        ld      d,120
        ld      bc,FM_ADDR_IO           ; 0x0708
        ld      a,0x60
        add     a,e
        out     (c),a
        inc     c
        out     (c),d
        dec     c
        add     a,0x08                  ; 0x68+ch
        out     (c),a
        inc     c
        out     (c),d
        dec     c
        add     a,0x08                  ; 0x70+ch
        out     (c),a
        inc     c
        out     (c),d
        dec     c
        add     a,0x08                  ; 0x78+ch
        out     (c),a
        inc     c
        out     (c),d
        dec     c
        ld      a,0x08
        out     (c),a
        inc     c
        out     (c),e
        jr      icr_done
icr_psg1:
        ld      (ix+CH_PORT),PSG1_IO
        ld      (ix+CH_DCSG),a          ; a = 0-2
        jr      icr_done
icr_n1:
        ld      (ix+CH_PORT),PSG1_IO
        ld      (ix+CH_DCSG),3
        ld      (ix+CH_FLAGS),2
        ld      (ix+CH_NOISE),1         ; 波形初期値 = white (@WN1 相当)
        jr      icr_done
icr_psg2:
        sub     4                       ; 4-6 -> 0-2
        ld      (ix+CH_PORT),PSG2_IO
        ld      (ix+CH_DCSG),a
        jr      icr_done
icr_n2:
        ld      (ix+CH_PORT),PSG2_IO
        ld      (ix+CH_DCSG),3
        ld      (ix+CH_FLAGS),2
        ld      (ix+CH_NOISE),1         ; 波形初期値 = white (@WN1 相当)
        jr      icr_done
icr_beep:
        ld      (ix+CH_PORT),0
        ld      (ix+CH_DCSG),0
        ld      (ix+CH_FLAGS),4
icr_done:
        pop     hl
        pop     de
        pop     bc
        pop     af
        ret

; ============================================================================
; 周波数テーブル (ノート 0-127、セミトーン絶対値 A4 = 69 = 440Hz)
;   note_dctbl:    DCSG トーン period (10bit)
;   note_dcntbl:   DCSG @IN (トーン 3 ノイズ統合) 用 period (15 倍周波数, 10bit)
;   note_beep_tbl: 8253 Ch.0 カウンタ値 (16bit)
; ============================================================================
        dctbl   note_dctbl, 0, 127
        dcntbl  note_dcntbl, 0, 127
        beeptbl note_beep_tbl, 0, 127

; ---- MZSD 音楽データはこの位置に配置される (統合環境が書き込む)
; @@MUSIC_DATA_BEGIN@@
music_data:

