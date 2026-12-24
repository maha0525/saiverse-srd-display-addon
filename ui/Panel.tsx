"use client";

/**
 * Spatial Reality Display (ELF-MN1) Addon - AddonManager 内表示パネル。
 *
 * frontend/scripts/sync-addon-panels.mjs により build 時に
 * frontend/src/addon-panels/saiverse-srd-display-addon/Panel.tsx へコピーされ、
 * AddonManagerModal の AddonCard 内で動的読み込みされる。
 */
import React, { useCallback, useEffect, useRef, useState } from "react";

import "./theme.module.css";

interface AddonPanelProps {
    addon: {
        addon_name: string;
        display_name: string;
        version: string;
        description?: string;
    };
    personas: { id: string; name: string }[];
    addonApiBase: string;
    onConfigChanged?: () => void | Promise<void>;
}

interface LiveBridgeSummary {
    viewer_count: number;
    publisher_count: number;
    has_snapshot: boolean;
    building_name: string | null;
    persona_name: string | null;
    has_vrm: boolean;
}

interface SrdStatus {
    status: string;
    addon: string;
    viewer_running: boolean;
    viewer_pid: number | null;
    viewer_managed: boolean;
    auto_launch_on_startup: boolean;
    elf_mn1_connected: boolean;
    elf_mn1_device: string | null;
    godot_exe_configured: boolean;
    godot_exe_exists: boolean;
    godot_exe_path: string | null;
    godot_exe_source: string;
    ws_url: string;
    live_bridge: LiveBridgeSummary;
}

const POLL_MS = 3000;

const SHORTCUTS: { keys: string; desc: string }[] = [
    { keys: "↑ / ↓", desc: "ズーム (カメラ距離)" },
    { keys: "W / S", desc: "手前への飛び出し / 奥行き" },
    { keys: "Q / E", desc: "視点の上下移動" },
    { keys: "← / →", desc: "ペルソナの向き (回転)" },
    { keys: "B", desc: "部屋の内装背景 ON / OFF" },
    { keys: "L", desc: "アイコンタクト ON / OFF" },
    { keys: "1 / 2 / 3", desc: "明るさプリセット" },
    { keys: "R", desc: "表示位置・ズームを初期化" },
    { keys: "F5", desc: "ビューアをクリーン再起動" },
    { keys: "Esc", desc: "ビューアを終了" },
];

function godotSourceLabel(source: string): string {
    switch (source) {
        case "addon_data":
            return "自動配置 (addon_data)";
        case "addon_param":
            return "詳細設定";
        case "env":
            return "環境変数";
        case "addon_dir":
            return "アドオン内";
        default:
            return "未配置";
    }
}

export default function SrdDisplayPanel({
    addonApiBase,
    onConfigChanged,
}: AddonPanelProps) {
    const [status, setStatus] = useState<SrdStatus | null>(null);
    const [loading, setLoading] = useState<boolean>(true);
    const [busyAction, setBusyAction] = useState<"launch" | "stop" | "restart" | null>(null);
    const [autoLaunch, setAutoLaunch] = useState<boolean>(true);
    const [savingAutoLaunch, setSavingAutoLaunch] = useState<boolean>(false);
    const [error, setError] = useState<string | null>(null);
    const [notice, setNotice] = useState<string | null>(null);
    const mountedRef = useRef<boolean>(true);
    const delayedRefreshRef = useRef<number | null>(null);
    const fetchAbortRef = useRef<AbortController | null>(null);
    const saveChainRef = useRef<Promise<void>>(Promise.resolve());
    const pendingAutoLaunchSavesRef = useRef<number>(0);

    const fetchStatus = useCallback(async () => {
        fetchAbortRef.current?.abort();
        const controller = new AbortController();
        fetchAbortRef.current = controller;
        try {
            const res = await fetch(`${addonApiBase}/status`, {
                cache: "no-store",
                signal: controller.signal,
            });
            if (!res.ok) {
                throw new Error(`HTTP ${res.status}`);
            }
            const data: SrdStatus = await res.json();
            if (!mountedRef.current) return;
            setStatus(data);
            if (
                pendingAutoLaunchSavesRef.current === 0 &&
                typeof data.auto_launch_on_startup === "boolean"
            ) {
                setAutoLaunch(data.auto_launch_on_startup);
            }
            setError(null);
        } catch (err) {
            if (!mountedRef.current) return;
            if (err instanceof DOMException && err.name === "AbortError") return;
            setError(
                err instanceof Error
                    ? `状態を取得できませんでした: ${err.message}`
                    : "状態を取得できませんでした",
            );
        } finally {
            if (mountedRef.current) {
                setLoading(false);
            }
        }
    }, [addonApiBase]);

    const handleAutoLaunchToggle = useCallback(
        (next: boolean) => {
            setAutoLaunch(next);
            setError(null);
            pendingAutoLaunchSavesRef.current += 1;
            setSavingAutoLaunch(true);

            const task = async () => {
                try {
                    const cfgUrl = `${addonApiBase}/config`;
                    const curRes = await fetch(cfgUrl, { cache: "no-store" });
                    if (!curRes.ok) {
                        throw new Error(`HTTP ${curRes.status}`);
                    }
                    const curBody = (await curRes.json()) as {
                        params?: Record<string, unknown>;
                    };
                    const merged = {
                        ...(curBody.params ?? {}),
                        auto_launch_on_startup: next,
                    };
                    const putRes = await fetch(cfgUrl, {
                        method: "PUT",
                        headers: { "Content-Type": "application/json" },
                        body: JSON.stringify({ params: merged }),
                    });
                    if (!putRes.ok) {
                        const errBody = (await putRes.json().catch(() => ({}))) as {
                            detail?: string;
                        };
                        throw new Error(errBody.detail || `HTTP ${putRes.status}`);
                    }
                    await onConfigChanged?.();
                } catch (err) {
                    if (!mountedRef.current) return;
                    setAutoLaunch(!next);
                    setError(
                        err instanceof Error
                            ? `自動起動設定の保存に失敗しました: ${err.message}`
                            : "自動起動設定の保存に失敗しました",
                    );
                } finally {
                    pendingAutoLaunchSavesRef.current = Math.max(
                        0,
                        pendingAutoLaunchSavesRef.current - 1,
                    );
                    if (mountedRef.current && pendingAutoLaunchSavesRef.current === 0) {
                        setSavingAutoLaunch(false);
                    }
                }
            };

            saveChainRef.current = saveChainRef.current.then(task, task);
        },
        [addonApiBase, onConfigChanged],
    );

    useEffect(() => {
        mountedRef.current = true;
        void fetchStatus();
        const timer = window.setInterval(() => {
            void fetchStatus();
        }, POLL_MS);
        return () => {
            mountedRef.current = false;
            window.clearInterval(timer);
            if (delayedRefreshRef.current !== null) {
                window.clearTimeout(delayedRefreshRef.current);
                delayedRefreshRef.current = null;
            }
            fetchAbortRef.current?.abort();
        };
    }, [fetchStatus]);

    const runAction = useCallback(
        async (action: "launch" | "stop" | "restart") => {
            setBusyAction(action);
            setError(null);
            setNotice(null);
            try {
                const res = await fetch(`${addonApiBase}/${action}`, {
                    method: "POST",
                });
                const body = await res.json().catch(() => ({}));
                if (!res.ok) {
                    const detail =
                        typeof body?.detail === "string"
                            ? body.detail
                            : `HTTP ${res.status}`;
                    throw new Error(detail);
                }
                if (!mountedRef.current) return;
                if (action === "launch") {
                    setNotice(
                        body?.already_running
                            ? "ビューアはすでに起動中です。"
                            : "ビューアを起動しました (電源抜き差し自動復旧 ON)。",
                    );
                } else if (action === "restart") {
                    setNotice("ビューアをクリーン再起動しました。");
                } else {
                    setNotice("ビューアを終了しました。");
                }
                // 起動・終了の反映が少し遅れるため直後と 1.2 秒後に再取得する
                await fetchStatus();
                if (!mountedRef.current) return;
                if (delayedRefreshRef.current !== null) {
                    window.clearTimeout(delayedRefreshRef.current);
                }
                delayedRefreshRef.current = window.setTimeout(() => {
                    delayedRefreshRef.current = null;
                    if (mountedRef.current) {
                        void fetchStatus();
                    }
                }, 1200);
            } catch (err) {
                if (!mountedRef.current) return;
                setError(
                    err instanceof Error
                        ? err.message
                        : "操作に失敗しました",
                );
            } finally {
                if (mountedRef.current) {
                    setBusyAction(null);
                }
            }
        },
        [addonApiBase, fetchStatus],
    );

    const running = Boolean(status?.viewer_running);
    const godotReady = Boolean(status?.godot_exe_exists);
    const elfConnected = Boolean(status?.elf_mn1_connected);
    const bridge = status?.live_bridge;

    const liveLabel = (() => {
        if (!bridge) return "—";
        if (bridge.viewer_count > 0) {
            const parts: string[] = [];
            if (bridge.building_name) parts.push(bridge.building_name);
            if (bridge.persona_name) {
                parts.push(
                    `${bridge.persona_name} (${bridge.has_vrm ? "3D VRM" : "アクスタ"})`,
                );
            }
            return parts.length > 0 ? `連動中: ${parts.join(" / ")}` : "連動中 (待機)";
        }
        return running ? "ビューア接続待ち..." : "未接続";
    })();

    return (
        <div style={styles.root}>
            <div style={styles.headerRow}>
                <div style={styles.titleGroup}>
                    <span style={styles.title}>ELF-MN1 立体ビューア</span>
                    <span
                        style={{
                            ...styles.pill,
                            ...(running ? styles.pillOk : styles.pillOff),
                        }}
                    >
                        {loading ? "確認中..." : running ? "起動中" : "停止中"}
                    </span>
                </div>
                <button
                    type="button"
                    style={styles.refreshBtn}
                    onClick={() => void fetchStatus()}
                    disabled={busyAction !== null}
                >
                    更新
                </button>
            </div>

            <div style={styles.statusGrid}>
                <div style={styles.statusItem}>
                    <span style={styles.label}>ディスプレイ</span>
                    <span
                        style={{
                            ...styles.badge,
                            ...(elfConnected ? styles.pillOk : styles.pillWarn),
                        }}
                    >
                        {elfConnected
                            ? `ELF-MN1 接続中${status?.elf_mn1_device ? ` (${status.elf_mn1_device})` : ""}`
                            : "未検出 (接続待ち可)"}
                    </span>
                </div>

                <div style={styles.statusItem}>
                    <span style={styles.label}>Godot 4.8</span>
                    <span
                        style={{
                            ...styles.badge,
                            ...(godotReady ? styles.pillOk : styles.pillErr),
                        }}
                        title={status?.godot_exe_path ?? undefined}
                    >
                        {godotReady
                            ? `準備OK (${godotSourceLabel(status?.godot_exe_source ?? "")})`
                            : "未配置"}
                    </span>
                </div>

                <div style={{ ...styles.statusItem, gridColumn: "1 / -1" }}>
                    <span style={styles.label}>ルームビュー連動</span>
                    <span style={styles.valueText}>{liveLabel}</span>
                </div>
            </div>

            <div style={styles.actionsRow}>
                <button
                    type="button"
                    style={{
                        ...styles.btn,
                        ...styles.btnPrimary,
                        ...(busyAction !== null || running || !godotReady
                            ? styles.btnDisabled
                            : {}),
                    }}
                    disabled={busyAction !== null || running || !godotReady}
                    onClick={() => void runAction("launch")}
                >
                    {busyAction === "launch" ? "起動中..." : "ビューアを起動"}
                </button>

                <button
                    type="button"
                    style={{
                        ...styles.btn,
                        ...styles.btnSecondary,
                        ...(busyAction !== null || !running || !godotReady
                            ? styles.btnDisabled
                            : {}),
                    }}
                    disabled={busyAction !== null || !running || !godotReady}
                    onClick={() => void runAction("restart")}
                >
                    {busyAction === "restart" ? "再起動中..." : "再起動"}
                </button>

                <button
                    type="button"
                    style={{
                        ...styles.btn,
                        ...styles.btnDanger,
                        ...(busyAction !== null || !running ? styles.btnDisabled : {}),
                    }}
                    disabled={busyAction !== null || !running}
                    onClick={() => void runAction("stop")}
                >
                    {busyAction === "stop" ? "終了中..." : "停止"}
                </button>
            </div>

            <label style={styles.checkboxRow}>
                <input
                    type="checkbox"
                    checked={autoLaunch}
                    disabled={savingAutoLaunch}
                    onChange={(e) => handleAutoLaunchToggle(e.target.checked)}
                />
                <span>
                    SAIVerse 起動時にビューアを自動起動する（終了時に一緒に閉じます・ELF-MN1 未接続時は裏で待機）
                </span>
            </label>

            {!loading && !godotReady && (
                <div style={styles.warnBox}>
                    Godot 4.8 実行ファイルが見つかりません。アドオンのセットアップを実行するか、詳細設定の
                    「Godot 4.8 実行ファイル」を指定してください。
                </div>
            )}

            {notice && <div style={styles.noticeBox}>{notice}</div>}
            {error && <div style={styles.errorBox}>{error}</div>}

            <details style={styles.details}>
                <summary style={styles.summary}>操作キー・自動復旧について</summary>
                <div style={styles.shortcutNote}>
                    ELF-MN1 の電源抜き差しやウィンドウ位置ズレを検知すると、自動でクリーン再起動して復旧します。
                </div>
                <div style={styles.shortcutGrid}>
                    {SHORTCUTS.map((s) => (
                        <div key={s.keys} style={styles.shortcutRow}>
                            <kbd style={styles.kbd}>{s.keys}</kbd>
                            <span style={styles.shortcutDesc}>{s.desc}</span>
                        </div>
                    ))}
                </div>
            </details>
        </div>
    );
}

const styles: Record<string, React.CSSProperties> = {
    root: {
        marginTop: 12,
        padding: 12,
        borderRadius: 8,
        border: "1px solid var(--border-color, #cbd5e1)",
        background: "var(--srd-card-bg)",
        display: "flex",
        flexDirection: "column",
        gap: 10,
        fontSize: 13,
    },
    headerRow: {
        display: "flex",
        alignItems: "center",
        justifyContent: "space-between",
        gap: 8,
    },
    titleGroup: {
        display: "flex",
        alignItems: "center",
        gap: 8,
        flexWrap: "wrap",
    },
    title: {
        fontWeight: 600,
        fontSize: 14,
        color: "var(--text-primary, inherit)",
    },
    pill: {
        fontSize: 11,
        fontWeight: 600,
        padding: "2px 8px",
        borderRadius: 999,
        border: "1px solid transparent",
    },
    badge: {
        fontSize: 12,
        fontWeight: 500,
        padding: "2px 8px",
        borderRadius: 6,
        border: "1px solid transparent",
        width: "fit-content",
    },
    pillOk: {
        background: "var(--srd-ok-bg)",
        color: "var(--srd-ok-fg)",
        borderColor: "var(--srd-ok-border)",
    },
    pillWarn: {
        background: "var(--srd-warn-bg)",
        color: "var(--srd-warn-fg)",
        borderColor: "var(--srd-warn-border)",
    },
    pillOff: {
        background: "var(--srd-off-bg)",
        color: "var(--srd-off-fg)",
        borderColor: "var(--srd-off-border)",
    },
    pillErr: {
        background: "var(--srd-err-bg)",
        color: "var(--srd-err-fg)",
        borderColor: "var(--srd-err-border)",
    },
    refreshBtn: {
        padding: "4px 10px",
        borderRadius: 6,
        border: "1px solid var(--border-color, #cbd5e1)",
        background: "var(--srd-secondary-bg)",
        color: "var(--srd-secondary-fg)",
        fontSize: 12,
        cursor: "pointer",
    },
    statusGrid: {
        display: "grid",
        gridTemplateColumns: "repeat(auto-fit, minmax(200px, 1fr))",
        gap: 8,
    },
    statusItem: {
        display: "flex",
        flexDirection: "column",
        gap: 4,
    },
    label: {
        fontSize: 11,
        color: "var(--text-secondary, #64748b)",
    },
    valueText: {
        fontSize: 12,
        color: "var(--text-primary, inherit)",
        wordBreak: "break-word",
    },
    actionsRow: {
        display: "flex",
        flexWrap: "wrap",
        gap: 8,
        alignItems: "center",
    },
    btn: {
        padding: "6px 14px",
        borderRadius: 6,
        fontSize: 12,
        fontWeight: 600,
        cursor: "pointer",
        border: "1px solid transparent",
    },
    btnPrimary: {
        background: "var(--srd-primary-bg)",
        color: "var(--srd-primary-fg)",
    },
    btnSecondary: {
        background: "var(--srd-secondary-bg)",
        color: "var(--srd-secondary-fg)",
        borderColor: "var(--border-color, #cbd5e1)",
    },
    btnDanger: {
        background: "var(--srd-err-bg)",
        color: "var(--srd-err-fg)",
        borderColor: "var(--srd-err-border)",
    },
    btnDisabled: {
        opacity: 0.45,
        cursor: "not-allowed",
    },
    checkboxRow: {
        display: "flex",
        alignItems: "flex-start",
        gap: 8,
        fontSize: 12,
        lineHeight: 1.45,
        color: "var(--text-primary, inherit)",
        cursor: "pointer",
        userSelect: "none",
    },
    warnBox: {
        padding: "8px 10px",
        borderRadius: 6,
        fontSize: 12,
        background: "var(--srd-warn-bg)",
        color: "var(--srd-warn-fg)",
        border: "1px solid var(--srd-warn-border)",
    },
    noticeBox: {
        padding: "8px 10px",
        borderRadius: 6,
        fontSize: 12,
        background: "var(--srd-ok-bg)",
        color: "var(--srd-ok-fg)",
        border: "1px solid var(--srd-ok-border)",
    },
    errorBox: {
        padding: "8px 10px",
        borderRadius: 6,
        fontSize: 12,
        background: "var(--srd-err-bg)",
        color: "var(--srd-err-fg)",
        border: "1px solid var(--srd-err-border)",
    },
    details: {
        borderTop: "1px solid var(--border-color, #cbd5e1)",
        paddingTop: 8,
    },
    summary: {
        cursor: "pointer",
        fontSize: 12,
        fontWeight: 500,
        color: "var(--text-secondary, #64748b)",
        userSelect: "none",
    },
    shortcutNote: {
        marginTop: 8,
        marginBottom: 8,
        fontSize: 12,
        color: "var(--text-secondary, #64748b)",
    },
    shortcutGrid: {
        display: "grid",
        gridTemplateColumns: "repeat(auto-fit, minmax(210px, 1fr))",
        gap: "4px 12px",
    },
    shortcutRow: {
        display: "flex",
        alignItems: "center",
        gap: 8,
        fontSize: 12,
    },
    kbd: {
        display: "inline-block",
        minWidth: 60,
        textAlign: "center",
        padding: "1px 6px",
        borderRadius: 4,
        fontSize: 11,
        fontFamily: "monospace",
        background: "var(--srd-kbd-bg)",
        color: "var(--srd-kbd-fg)",
    },
    shortcutDesc: {
        color: "var(--text-primary, inherit)",
    },
};
