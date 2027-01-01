import React from 'react';
import {
  Users,
  CreditCard,
  Plus,
  BarChart3,
  Settings,
  ShoppingCart,
} from 'lucide-react';
import { usePermissions } from '../hooks/usePermissions';

interface MarkedBottomNavProps {
  currentScreen: string;
  onSelectScreen: (screen: string) => void;
  onOpenTxModal: () => void;
}

export const MarkedBottomNav: React.FC<MarkedBottomNavProps> = ({
  currentScreen,
  onSelectScreen,
  onOpenTxModal,
}) => {
  const { canViewReports } = usePermissions();
  return (
    <div className="fixed bottom-0 inset-x-0 z-40 bg-[#DCE9F5] border-t border-[#9BB7D0] px-2 py-1 md:hidden">
      <div className="flex items-center justify-around max-w-lg mx-auto relative">
        <button
          onClick={() => onSelectScreen('accounts')}
          className={`flex flex-col items-center justify-center py-1 px-2 rounded transition-colors min-w-[54px] ${
            currentScreen === 'accounts'
              ? 'text-[#0F4C81] bg-white border border-[#9BB7D0] font-bold'
              : 'text-[#2A4763] border border-transparent'
          }`}
        >
          <Users className="w-4 h-4" />
          <span className="text-[10px] mt-0.5 font-semibold">العملاء</span>
        </button>

        <button
          onClick={() => onSelectScreen('transactions')}
          className={`flex flex-col items-center justify-center py-1 px-2 rounded transition-colors min-w-[54px] ${
            currentScreen === 'transactions'
              ? 'text-[#0F4C81] bg-white border border-[#9BB7D0] font-bold'
              : 'text-[#2A4763] border border-transparent'
          }`}
        >
          <CreditCard className="w-4 h-4" />
          <span className="text-[10px] mt-0.5 font-semibold">الحركات</span>
        </button>

        <div className="relative -top-2 flex flex-col items-center">
          <button
            onClick={onOpenTxModal}
            className="w-10 h-10 rounded-full bg-[#0E7C6B] hover:bg-[#0B6658] text-white flex items-center justify-center shadow border-2 border-white"
            title="تسجيل عملية جديدة"
          >
            <Plus className="w-5 h-5" />
          </button>
          <span className="text-[9.5px] font-bold text-[#0F3152]">عملية</span>
        </div>

        {canViewReports ? (
          <button
            onClick={() => onSelectScreen('reports')}
            className={`flex flex-col items-center justify-center py-1 px-2 rounded transition-colors min-w-[54px] ${
              currentScreen === 'reports'
                ? 'text-[#0F4C81] bg-white border border-[#9BB7D0] font-bold'
                : 'text-[#2A4763] border border-transparent'
            }`}
          >
            <BarChart3 className="w-4 h-4" />
            <span className="text-[10px] mt-0.5 font-semibold">التقارير</span>
          </button>
        ) : (
          <button
            onClick={() => onSelectScreen('pos')}
            className={`flex flex-col items-center justify-center py-1 px-2 rounded transition-colors min-w-[54px] ${
              currentScreen === 'pos'
                ? 'text-[#0F4C81] bg-white border border-[#9BB7D0] font-bold'
                : 'text-[#2A4763] border border-transparent'
            }`}
          >
            <ShoppingCart className="w-4 h-4" />
            <span className="text-[10px] mt-0.5 font-semibold">نقطة البيع</span>
          </button>
        )}

        <button
          onClick={() => onSelectScreen('settings')}
          className={`flex flex-col items-center justify-center py-1 px-2 rounded transition-colors min-w-[54px] ${
            currentScreen === 'settings'
              ? 'text-[#0F4C81] bg-white border border-[#9BB7D0] font-bold'
              : 'text-[#2A4763] border border-transparent'
          }`}
        >
          <Settings className="w-4 h-4" />
          <span className="text-[10px] mt-0.5 font-semibold">الإعدادات</span>
        </button>
      </div>
    </div>
  );
};
