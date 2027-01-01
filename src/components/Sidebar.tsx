import React, { useEffect, useState } from 'react';
import {
  LayoutDashboard,
  ShoppingCart,
  Users,
  CreditCard,
  Receipt,
  Package,
  BarChart3,
  UserCheck,
  Settings,
  Database,
  LogOut,
  ShieldCheck,
  RefreshCw,
  Cloud,
  CloudOff,
  CheckCircle2,
  Clock,
  Laptop,
  Sparkles,
  Store,
  User as UserIcon,
  Image as ImageIcon,
  Pill,
  AlertTriangle,
  Layers,
  ClipboardList,
  SlidersHorizontal,
} from 'lucide-react';
import { subscribeSyncStatus, triggerImmediateSync, getAuthSession, getWorkspaceMode } from '../services/syncQueueService';
import { SyncQueueStats, AuthSession } from '../types';
import { usePermissions } from '../hooks/usePermissions';

interface NavItem {
  id: string;
  label: string;
  icon: React.ComponentType<{ className?: string }>;
  badge?: number;
}

interface NavSection {
  title: string;
  items: NavItem[];
}

interface SidebarProps {
  currentScreen: string;
  onSelectScreen: (screen: string) => void;
  accountsCount: number;
  userEmail: string;
  onLogout: () => void;
  onOpenChangelog?: () => void;
  onOpenPromo?: () => void;
  onOpenFacilities?: () => void;
  isPharmacyFacility?: boolean;
  className?: string;
}

export const Sidebar: React.FC<SidebarProps> = ({
  currentScreen,
  onSelectScreen,
  accountsCount,
  userEmail,
  onLogout,
  onOpenChangelog,
  onOpenPromo,
  onOpenFacilities,
  isPharmacyFacility = false,
  className,
}) => {
  const [syncStats, setSyncStats] = useState<SyncQueueStats>({
    total: 0,
    pending: 0,
    syncing: 0,
    synced: 0,
    failed: 0,
    last_sync_timestamp: 0,
  });
  const [isOnline, setIsOnline] = useState(true);
  const [isSyncing, setIsSyncing] = useState(false);
  const [session, setSession] = useState<AuthSession>(getAuthSession());
  const [mode, setMode] = useState<'individual' | 'enterprise'>('enterprise');
  const { canViewReports, isAdmin, role } = usePermissions();

  useEffect(() => {
    setMode(getWorkspaceMode());
    const unsub = subscribeSyncStatus((stats, online, syncing) => {
      setSyncStats(stats);
      setIsOnline(online);
      setIsSyncing(syncing);
      setSession(getAuthSession());
      setMode(getWorkspaceMode());
    });
    return unsub;
  }, []);

  const handleManualSync = async () => {
    try {
      await triggerImmediateSync();
    } catch {}
  };

  const navSections: NavSection[] = [
    {
      title: 'الرئيسية',
      items: [
        { id: 'dashboard', label: 'لوحة التحكم', icon: LayoutDashboard },
        {
          id: 'pos',
          label: isPharmacyFacility ? 'نقطة البيع الصيدلانية' : 'نقطة البيع (POS)',
          icon: ShoppingCart,
        },
        ...(!isPharmacyFacility
          ? [{ id: 'pharmacy', label: 'قالب الصيدليات', icon: Pill }]
          : []),
        { id: 'assistant', label: 'روبوت المحاسب الذكي', icon: Sparkles },
      ],
    },
    ...(isPharmacyFacility
      ? [
          {
            title: 'أقسام الصيدلية',
            items: [
              { id: 'pharmacy_alerts', label: 'الصلاحية والنواقص', icon: AlertTriangle },
              { id: 'pharmacy_purchases', label: 'المشتريات والبونص', icon: Layers },
              { id: 'pharmacy_clinical', label: 'البدائل والوصفات', icon: ClipboardList },
              { id: 'pharmacy_ops', label: 'الوردية والجرد والحركة', icon: SlidersHorizontal },
            ],
          },
        ]
      : []),
    {
      title: 'الحسابات والعمليات',
      items: [
        { id: 'accounts', label: 'الحسابات والعملاء', icon: Users, badge: accountsCount },
        { id: 'transactions', label: 'العمليات المالية', icon: CreditCard },
        { id: 'vouchers', label: 'السندات والقيود', icon: Receipt },
      ],
    },
    {
      title: 'المخزون والتقارير',
      items: [
        {
          id: 'inventory',
          label: isPharmacyFacility ? 'المخزون والتشغيلات' : 'المخزون والأصناف',
          icon: Package,
        },
        ...(canViewReports ? [{ id: 'reports', label: 'التقارير والإحصائيات', icon: BarChart3 }] : []),
      ],
    },
    {
      title: 'الإدارة والنظام',
      items: [
        ...(isAdmin ? [{ id: 'users', label: 'المستخدمون والصلاحيات', icon: UserCheck }] : []),
        { id: 'settings', label: mode === 'individual' ? 'إعدادات الحساب الفردي' : 'إعدادات المنشأة', icon: Settings },
        { id: 'backup', label: 'النسخ الاحتياطي للبيانات', icon: Database },
      ],
    },
  ];

  const showOwnerCircle = isAdmin || mode === 'individual';

  return (
    <aside className={className || "hidden md:flex w-56 bg-[#0F3152] text-[#DCE9F5] flex-col shrink-0 h-screen sticky top-0 border-l border-[#092138] select-none z-20"}>
      {/* Header / Brand Profile Section */}
      <div className="px-2.5 py-2 border-b border-[#1A4369] bg-[#0B2640] flex items-center gap-2">
        {showOwnerCircle ? (
          <div className="relative cursor-pointer shrink-0" onClick={() => onSelectScreen('settings')} title="إعدادات الحساب">
            <div className="w-7 h-7 rounded bg-[#0F4C81] border border-[#2C6BA0] flex items-center justify-center text-xs text-white font-bold">
              {(session?.store_id || 'N').charAt(0).toUpperCase()}
            </div>
            <div className="absolute -bottom-0.5 -left-0.5 w-2.5 h-2.5 rounded-full bg-[#0E7C6B] border border-[#0B2640]" />
          </div>
        ) : (
          <div className="w-7 h-7 rounded bg-[#163F66] border border-[#2A5A86] flex items-center justify-center text-[#93C5FD] shrink-0">
            <UserIcon className="w-3.5 h-3.5" />
          </div>
        )}

        <div className="min-w-0 flex-1">
          <div className="flex items-center gap-1 flex-wrap">
            <h1 className="font-bold text-[11px] text-white truncate max-w-[100px]">
              {showOwnerCircle ? (session?.store_id || 'متجر نكسورا') : 'نقطة بيع الموظف'}
            </h1>
            <span className="px-1 py-0 rounded text-[9px] font-bold bg-[#163F66] text-[#CBE0F4] border border-[#2A5A86] shrink-0">
              {mode === 'individual'
                ? 'فردي'
                : (role === 'admin'
                    ? 'مدير'
                    : (role === 'accountant'
                        ? 'محاسب'
                        : (role === 'dataentry' ? 'إدخال' : 'كاشير')))}
            </span>
          </div>
          <p className="text-[10px] text-[#9BB7D0] truncate font-mono leading-tight" title={userEmail || session?.user_email}>
            {showOwnerCircle ? (userEmail || session?.user_email || '') : 'جلسة نشطة'}
          </p>
        </div>
      </div>

      {/* Session Context Banner */}
      <div className="px-2.5 py-1 bg-[#092138] border-b border-[#1A4369] text-[9.5px] flex items-center justify-between text-[#9BB7D0]">
        <div className="flex items-center gap-1 truncate">
          <Laptop className="w-2.5 h-2.5 text-[#7CA2C4] shrink-0" />
          <span className="truncate font-mono" title={`الجهاز: ${session?.device_id}`}>
            {session?.device_id || 'DEV-LOCAL'}
          </span>
        </div>
        <span className="text-[9px] text-[#A8C6E2]">
          {mode === 'individual' ? 'محلي' : 'مزامنة'}
        </span>
      </div>

      {/* Navigation list */}
      <div className="flex-1 overflow-y-auto px-2 py-2 space-y-2.5">
        {navSections.map((section, idx) => (
          <div key={idx}>
            <div className="text-[9.5px] font-bold text-[#8DB0D1] px-2 mb-1">
              {section.title}
            </div>
            <div className="space-y-0.5">
              {section.items.map((item) => {
                const Icon = item.icon;
                const active = currentScreen === item.id;
                return (
                  <button
                    key={item.id}
                    id={`nav-${item.id}`}
                    onClick={() => onSelectScreen(item.id)}
                    className={`w-full flex items-center gap-2 px-2 py-1.5 rounded text-[11px] font-semibold transition-colors text-right ${
                      active
                        ? 'bg-[#0F4C81] text-white border border-[#2C6BA0] font-bold'
                        : 'text-[#DCE9F5] border border-transparent hover:text-white hover:bg-[#174066]'
                    }`}
                  >
                    <Icon className={`w-3.5 h-3.5 shrink-0 ${active ? 'text-white' : 'text-[#8FB2D1]'}`} />
                    <span className="flex-1 truncate">{item.label}</span>
                    {typeof item.badge === 'number' && item.badge > 0 && (
                      <span
                        className={`text-[9.5px] px-1.5 py-0 rounded font-bold tabular-nums ${
                          active
                            ? 'bg-[#092842] text-white'
                            : 'bg-[#174066] text-[#CBE0F4]'
                        }`}
                      >
                        {item.badge}
                      </span>
                    )}
                  </button>
                );
              })}
            </div>
          </div>
        ))}
      </div>

      {/* Offline-First Sync Queue Widget */}
      <div className="p-2 bg-[#0B2640] border-t border-[#1A4369] text-[10px] space-y-1.5 text-[#A8C6E2]">
        <div className="flex items-center justify-between">
          <div className="flex items-center gap-1">
            {mode === 'individual' ? (
              <span className="flex items-center gap-1 text-[#93C5FD] font-semibold">
                <ShieldCheck className="w-3 h-3" />
                <span>تشغيل محلي</span>
              </span>
            ) : isOnline ? (
              <span className="flex items-center gap-1 text-[#6EE7B7] font-semibold">
                <Cloud className="w-3 h-3" />
                <span>متصل</span>
              </span>
            ) : (
              <span className="flex items-center gap-1 text-[#FCD34D] font-semibold">
                <CloudOff className="w-3 h-3" />
                <span>غير متصل</span>
              </span>
            )}
          </div>
          {mode !== 'individual' && (
            <button
              onClick={handleManualSync}
              disabled={isSyncing || !isOnline}
              className="p-0.5 rounded text-[#A8C6E2] hover:text-white hover:bg-[#174066] disabled:opacity-40 transition-colors"
              title="مزامنة فورية"
            >
              <RefreshCw className={`w-3 h-3 ${isSyncing ? 'animate-spin text-[#93C5FD]' : ''}`} />
            </button>
          )}
        </div>

        {mode !== 'individual' && (
          <div className="flex items-center justify-between text-[9.5px] px-1.5 py-1 rounded bg-[#092138] border border-[#1A4369]">
            <div className="flex items-center gap-1">
              <Clock className="w-2.5 h-2.5 text-[#FCD34D]" />
              <span>الطابور:</span>
            </div>
            <div className="font-mono">
              {syncStats.pending > 0 ? (
                <span className="text-[#FCD34D] font-bold">{syncStats.pending} معلق</span>
              ) : (
                <span className="text-[#6EE7B7] flex items-center gap-0.5">
                  <CheckCircle2 className="w-2.5 h-2.5" />
                  <span>مكتمل</span>
                </span>
              )}
            </div>
          </div>
        )}

        <button
          id="btn-sidebar-logout"
          onClick={onLogout}
          className="w-full flex items-center justify-center gap-1.5 py-1.5 px-2 rounded bg-[#7F1D1D]/30 hover:bg-[#7F1D1D]/50 text-[#FECACA] border border-[#991B1B]/50 text-[10.5px] font-bold transition-colors"
        >
          <LogOut className="w-3 h-3" />
          <span>{isAdmin ? 'خروج المدير المحمي' : 'تسجيل خروج'}</span>
        </button>

        {onOpenPromo && (
          <button
            type="button"
            onClick={onOpenPromo}
            className="w-full flex items-center justify-center gap-1.5 py-1 px-2 rounded bg-[#0E7C6B]/25 hover:bg-[#0E7C6B]/40 text-[#A7F3D0] border border-[#0E7C6B]/50 text-[10.5px] font-bold transition-colors"
          >
            <ImageIcon className="w-3 h-3" />
            <span>صورة حالة الواتساب</span>
          </button>
        )}

        <div className="flex items-center justify-between text-[9.5px] text-[#8DB0D1] pt-0.5">
          <button
            type="button"
            onClick={onOpenChangelog}
            className="flex items-center gap-1 text-[#93C5FD] hover:text-white transition-colors"
            title="عرض الجديد في التحديث"
          >
            <Sparkles className="w-2.5 h-2.5" />
            <span>ما الجديد؟</span>
          </button>
          <span className="font-mono text-[#A8C6E2] font-bold">v3.98.70</span>
        </div>
      </div>
    </aside>
  );
};
