import React, { useState } from 'react';
import { Bell, Plus, RefreshCw, UserPlus, HelpCircle, Menu, Shield, Building2, ChevronDown } from 'lucide-react';
import { SyncArrowsIndicator } from './SyncArrowsIndicator';

interface HeaderProps {
  title: string;
  onRefresh: () => void;
  onOpenTxModal: () => void;
  onOpenAccountModal: () => void;
  onOpenHelpGuide?: () => void;
  onOpenMobileMenu?: () => void;
  onOpenLogin?: () => void;
  currentFacilityName?: string;
  onOpenFacilities?: () => void;
  isLoading?: boolean;
  onShowToast?: (msg: string, type?: 'success' | 'error' | 'info') => void;
}

export const Header: React.FC<HeaderProps> = ({
  title,
  onRefresh,
  onOpenTxModal,
  onOpenAccountModal,
  onOpenHelpGuide,
  onOpenMobileMenu,
  onOpenLogin,
  currentFacilityName,
  onOpenFacilities,
  isLoading,
  onShowToast,
}) => {
  const [isNotifOpen, setIsNotifOpen] = useState(false);
  const [notifications, setNotifications] = useState([
    {
      id: 'n1',
      title: 'نظام المزامنة والترخيص السحابي',
      body: 'جميع الخدمات السحابية ومحرك المزامنة اللحظية تعمل بكفاءة.',
      time: 'الآن',
      unread: true,
    },
    {
      id: 'n2',
      title: 'المساعد المحاسبي الذكي (Gemini AI)',
      body: 'جاهز لتحليل القيود والفواتير والأرصدة المالية في أي وقت.',
      time: 'منذ 5 دقائق',
      unread: true,
    },
  ]);

  const unreadCount = notifications.filter((n) => n.unread).length;

  return (
    <header className="h-11 bg-[#DCE9F5] border-b border-[#9BB7D0] px-2.5 sm:px-3.5 flex items-center justify-between gap-2 sticky top-0 z-10">
      <div className="flex items-center gap-2 min-w-0">
        {onOpenMobileMenu && (
          <button
            onClick={onOpenMobileMenu}
            className="md:hidden p-1 text-[#0F3152] hover:bg-[#CFE0EF] rounded transition-colors"
            title="القائمة الجانبية"
          >
            <Menu className="w-4 h-4" />
          </button>
        )}
        <div className="min-w-0">
          <h2 className="text-xs sm:text-[13px] font-bold text-[#0F3152] truncate leading-tight">{title}</h2>
          <p className="text-[10px] text-[#335270] leading-none hidden sm:block">سجل المبيعات والديون • نظام محلي متكامل</p>
        </div>

        {/* محدد ومبدل المنشأة أو الفرع */}
        {onOpenFacilities && (
          <button
            onClick={onOpenFacilities}
            className="hidden sm:flex items-center gap-1.5 h-7 px-2 bg-white hover:bg-[#EEF4FA] text-[#0F4C81] border border-[#9BB7D0] rounded text-[11px] font-bold transition-colors shrink-0"
            title="إدارة المنشآت والفروع المتعددة والتبديل بينها"
          >
            <Building2 className="w-3.5 h-3.5 text-[#0F4C81] shrink-0" />
            <span className="truncate max-w-[190px]">{currentFacilityName || 'الفرع الرئيسي'}</span>
            <ChevronDown className="w-3 h-3 text-[#3B5978] shrink-0" />
          </button>
        )}
      </div>

      <div className="flex items-center gap-1.5 shrink-0">
        {onOpenHelpGuide && (
          <button
            id="btn-header-help-guide"
            onClick={onOpenHelpGuide}
            className="hidden sm:flex items-center gap-1 h-7 px-2 text-[10.5px] font-bold text-[#0F4C81] bg-white hover:bg-[#EEF4FA] rounded transition-colors border border-[#9BB7D0]"
            title="دليل الاستخدام والترحيب"
          >
            <HelpCircle className="w-3 h-3" />
            <span className="hidden xl:inline">دليل الاستخدام</span>
          </button>
        )}

        <SyncArrowsIndicator onShowToast={onShowToast} />

        {onOpenLogin && (
          <button
            id="btn-header-login"
            onClick={onOpenLogin}
            className="flex items-center gap-1 h-7 px-2 text-[10.5px] font-bold text-[#0F3152] bg-white hover:bg-[#EEF4FA] rounded transition-colors border border-[#9BB7D0]"
            title="تسجيل الدخول لمنشأة أو حساب فردي"
          >
            <Shield className="w-3 h-3 text-[#0F4C81]" />
            <span className="hidden md:inline">دخول المدير</span>
          </button>
        )}

        <button
          id="btn-header-refresh"
          onClick={onRefresh}
          disabled={isLoading}
          className="h-7 w-7 flex items-center justify-center text-[#0F3152] bg-white hover:bg-[#EEF4FA] border border-[#9BB7D0] rounded transition-colors"
          title="تحديث البيانات"
        >
          <RefreshCw className={`w-3.5 h-3.5 ${isLoading ? 'animate-spin text-[#0F4C81]' : ''}`} />
        </button>

        <button
          id="btn-header-add-account"
          onClick={onOpenAccountModal}
          className="hidden sm:flex items-center gap-1 h-7 px-2 text-[10.5px] font-bold text-[#0F3152] bg-white hover:bg-[#EEF4FA] border border-[#9BB7D0] rounded transition-colors"
        >
          <UserPlus className="w-3.5 h-3.5 text-[#0F4C81]" />
          <span>حساب جديد</span>
        </button>

        <button
          id="btn-header-add-tx"
          onClick={onOpenTxModal}
          className="flex items-center gap-1 h-7 px-2.5 text-[11px] font-bold text-white bg-[#0E7C6B] hover:bg-[#0B6658] rounded transition-colors"
        >
          <Plus className="w-3.5 h-3.5" />
          <span>عملية جديدة</span>
        </button>

        {/* رمز الإشعارات بأيقونة خطية متناسقة */}
        <div className="relative">
          <button
            id="btn-header-notifications"
            onClick={() => setIsNotifOpen(!isNotifOpen)}
            className="relative flex items-center justify-center w-7 h-7 bg-white hover:bg-[#EEF4FA] border border-[#9BB7D0] text-[#0F4C81] rounded transition-colors"
            title="الإشعارات والتنبيهات"
          >
            <Bell className="w-3.5 h-3.5" />
            {unreadCount > 0 && (
              <span className="absolute -top-1 -right-1 min-w-[14px] h-3.5 px-0.5 rounded-full bg-[#B91C1C] text-white text-[9px] font-bold flex items-center justify-center">
                {unreadCount}
              </span>
            )}
          </button>

          {isNotifOpen && (
            <div className="absolute left-0 mt-1.5 w-72 bg-white rounded shadow-xl border border-[#9BB7D0] z-50 overflow-hidden text-right">
              <div className="px-3 py-2 bg-[#0F4C81] text-white flex items-center justify-between">
                <div className="flex items-center gap-1.5">
                  <Bell className="w-3.5 h-3.5" />
                  <span className="text-[11px] font-bold">مركز الإشعارات والتنبيهات</span>
                </div>
                {unreadCount > 0 && (
                  <button
                    onClick={() =>
                      setNotifications((prev) => prev.map((n) => ({ ...n, unread: false })))
                    }
                    className="text-[10px] font-semibold text-[#CBE0F4] hover:text-white"
                  >
                    تحديد كمقروء
                  </button>
                )}
              </div>
              <div className="max-h-64 overflow-y-auto divide-y divide-[#D5E1EC]">
                {notifications.map((n) => (
                  <div
                    key={n.id}
                    onClick={() =>
                      setNotifications((prev) =>
                        prev.map((item) => (item.id === n.id ? { ...item, unread: false } : item))
                      )
                    }
                    className={`p-2.5 cursor-pointer transition-colors ${
                      n.unread ? 'bg-[#EEF4FA] hover:bg-[#E2ECF5]' : 'hover:bg-[#F6F9FC]'
                    }`}
                  >
                    <div className="flex items-center justify-between gap-2 mb-0.5">
                      <span className="text-[11px] font-bold text-[#0F1E2E]">{n.title}</span>
                      <span className="text-[9.5px] text-[#54708A]">{n.time}</span>
                    </div>
                    <p className="text-[10.5px] text-[#2A4763] leading-snug">{n.body}</p>
                  </div>
                ))}
              </div>
            </div>
          )}
        </div>
      </div>
    </header>
  );
};
