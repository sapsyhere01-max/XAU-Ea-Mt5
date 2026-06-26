//+------------------------------------------------------------------+
//| XAU Confluence EA - 3-Lens (Ribbon + Breakout + CVD) (MT5)        |
//|                                                                  |
//| ENTRY STRATEGY (new): a trade is taken only when all three       |
//| independent lenses agree on the same direction (strict AND):     |
//|   Lens 1 - EMA ribbon trend (fast/slow) + optional slope         |
//|   Lens 2 - Donchian close-breakout + tick-volume confirmation     |
//|   Lens 3 - proxy-CVD order-flow confirmation                     |
//| All three lenses are computed on the chart timeframe.            |
//|                                                                  |
//| MANAGEMENT / RISK (carried over unchanged from the Supply &      |
//| Demand EA): RiskDollars sizing, break-even + partial close,      |
//| daily-loss cap + cooldown, IST/USD-news blocks, timed profit     |
//| exit, direction-flip close, and MAE/MFE CSV logging.             |
//| Stop is now ATR-based; take-profit is a single R-multiple.       |
//+------------------------------------------------------------------+
#property strict
#property version   "2.00"
#include <Trade/Trade.mqh>
CTrade trade;

//--------------------------------------------------
// ENUMS
//--------------------------------------------------
enum ENUM_DAILY_LOSS_TYPE
{
   DAILY_LOSS_GROSS = 0,  // Gross: sum of losing deals only; wins are ignored
   DAILY_LOSS_NET   = 1   // Net: bot stops only when total day P&L falls below -MaxDailyLossDollars
};

//--------------------------------------------------
// INPUTS
//--------------------------------------------------
// --- Money / Risk (kept) ---
input double RiskDollars             = 50.0;   // Risk per trade in dollars
input double MaxDailyLossDollars     = 200.0;  // Max daily loss in dollars before bot stops for the day
input ENUM_DAILY_LOSS_TYPE DailyLossType = DAILY_LOSS_GROSS; // Daily loss calculation: Gross or Net
input double RR2                     = 1.5;    // Take-profit as a multiple of risk (R)
input double BEatRR                  = 1.0;    // Break-even trigger: RR multiple price must reach (0 = disabled)
input double PartialClosePct         = 50.0;   // % of position to close when break-even triggers (0 = no partial close)
input double MaxSLPips               = 500.0;  // Skip trade if SL distance exceeds this many pips

// --- Stop loss (ATR) ---
input int    ATRperiod               = 14;     // ATR lookback (volatility) for the stop
input double ATRmultSL               = 1.2;    // Stop distance = this x ATR (lower = tighter)

// --- Lens 1: EMA trend ribbon ---
input int    EMAfast                 = 21;     // Fast EMA period
input int    EMAslow                 = 50;     // Slow EMA period
input bool   UseSlope                = true;   // Also require the fast EMA to be moving our way

// --- Lens 2: Donchian breakout + volume float ---
input int    BreakLookback           = 20;     // Bars used for the breakout high/low level
input bool   UseVolFilter            = true;   // Require the breakout bar to have above-average volume
input int    VolAvgPeriod            = 20;     // Bars used for the volume average
input double VolMult                 = 1.2;    // Breakout volume must exceed average x this

// --- Lens 3: proxy-CVD order flow ---
input bool   UseCVD                  = true;   // Require order-flow (proxy-CVD) to agree with direction
input int    CVDlookback             = 14;     // Bars summed for the proxy-CVD window
input bool   CVDrising               = true;   // Also require CVD to be building (not just the right sign)

// --- Trade control (kept) ---
input int    MaxOpenTrades           = 1;      // max running trades on this symbol
input bool   CloseOnDirectionFlip    = true;   // Close opposite-direction trades before opening a new one
input double MaxTradeDurationHours   = 10.0;   // Close profitable trades open >= this many hours (0 = disabled)

// --- Filters (kept + spread cap) ---
input bool   BlockIST_3to5           = true;   // block trading from 03:00-05:00 IST (toggle)
input bool   BlockUSDNews            = true;   // block trading around USD news times (toggle)
input string USDNewsTimes            = "";     // Paste USD news datetimes in SERVER TIME, separated by semicolons
input int    MaxSpreadPoints         = 50;     // Skip new entries when spread exceeds this many points (0 = disabled)

// --- Logging (kept) ---
input bool   EnableLogging           = true;   // Log closed trades to Experts tab + CSV file

//--------------------------------------------------
// GLOBALS
//--------------------------------------------------
datetime CooldownUntil = 0;
double   DailyLoss     = 0;
double   DailyProfit   = 0;
int      StoredDay     = -1;
int      emaFastH, emaSlowH, atrH;
datetime lastBarTime   = 0;

// Log file
int g_LogFile = INVALID_HANDLE;

// Per-trade tracking arrays (MAE / MFE + entry conditions)
ulong              g_Tickets[];
double             g_MinPrice[];
double             g_MaxPrice[];
datetime           g_EntryTime[];
double             g_EntryPrice[];
ENUM_POSITION_TYPE g_PosType[];
double             g_EntrySL[];
double             g_EntryTP[];
double             g_EntryLot[];
double             g_EntryFast[];
double             g_EntrySlow[];
double             g_EntryCVD[];
bool               g_EntryBull[];
int                g_TrackCount = 0;

//--------------------------------------------------
double Pip()
{
   return (_Digits == 3 || _Digits == 5) ? _Point * 10 : _Point;
}

//--------------------------------------------------
int OnInit()
{
   emaFastH = iMA (_Symbol, _Period, EMAfast, 0, MODE_EMA, PRICE_CLOSE);
   emaSlowH = iMA (_Symbol, _Period, EMAslow, 0, MODE_EMA, PRICE_CLOSE);
   atrH     = iATR(_Symbol, _Period, ATRperiod);
   if(emaFastH == INVALID_HANDLE || emaSlowH == INVALID_HANDLE || atrH == INVALID_HANDLE)
      return INIT_FAILED;

   // Open CSV log file
   if(EnableLogging)
   {
      string fname  = _Symbol + "_EA_Trades.csv";
      bool   exists = FileIsExist(fname);
      g_LogFile = FileOpen(fname, FILE_READ|FILE_WRITE|FILE_TXT|FILE_ANSI);
      if(g_LogFile != INVALID_HANDLE)
      {
         if(!exists)
            FileWriteString(g_LogFile,
               "Ticket,Direction,Result,EntryTime,CloseTime,EntryPrice,ClosePrice,"
               "OriginalSL,TP,Lot,Profit,MAE_pips,MFE_pips,CloseReason,"
               "TrendAtEntry,EMAfast,EMAslow,CVD\n");
         else
            FileSeek(g_LogFile, 0, SEEK_END);
      }
   }
   return INIT_SUCCEEDED;
}

//--------------------------------------------------
void OnDeinit(const int reason)
{
   if(emaFastH != INVALID_HANDLE) IndicatorRelease(emaFastH);
   if(emaSlowH != INVALID_HANDLE) IndicatorRelease(emaSlowH);
   if(atrH     != INVALID_HANDLE) IndicatorRelease(atrH);
   if(g_LogFile != INVALID_HANDLE) { FileClose(g_LogFile); g_LogFile = INVALID_HANDLE; }
}

//==================================================
// LENS 1: EMA TREND RIBBON (+ optional slope)
//==================================================
// Reads the fast EMA on the last two closed bars (shift 1 and 2) and the
// slow EMA on the last closed bar (shift 1). trendBull/trendBear follow the
// doc: fast vs slow stack, plus an optional "fast moving our way" slope test.
bool GetRibbon(double &fast0, double &fast1, double &slow0)
{
   double f[], s[];
   ArraySetAsSeries(f, true);
   ArraySetAsSeries(s, true);
   if(CopyBuffer(emaFastH, 0, 1, 2, f) < 2) return false;
   if(CopyBuffer(emaSlowH, 0, 1, 1, s) < 1) return false;
   fast0 = f[0];   // shift 1 (last closed bar)
   fast1 = f[1];   // shift 2 (bar before)
   slow0 = s[0];   // shift 1
   return true;
}

//==================================================
// LENS 2: DONCHIAN CLOSE-BREAKOUT + VOLUME FLOAT
//==================================================
// The breakout bar is the last closed bar (shift 1). The level it must beat is
// built only from the bars BEFORE it (shift 2 .. BreakLookback+1) so the bar is
// never compared against itself. A breakout requires a CLOSE beyond the level.
bool ComputeBreakout(bool &up, bool &down)
{
   up = false; down = false;
   int hiShift = iHighest(_Symbol, _Period, MODE_HIGH, BreakLookback, 2);
   int loShift = iLowest (_Symbol, _Period, MODE_LOW,  BreakLookback, 2);
   if(hiShift < 0 || loShift < 0) return false;
   double priorHigh = iHigh(_Symbol, _Period, hiShift);
   double priorLow  = iLow (_Symbol, _Period, loShift);
   double c1        = iClose(_Symbol, _Period, 1);
   up   = (c1 > priorHigh);
   down = (c1 < priorLow);
   return true;
}

// Tick-volume confirmation: the breakout bar's volume must exceed the recent
// average by VolMult. Gold CFDs rarely report real volume, so tick volume is
// used as an activity proxy.
bool ComputeVolOK()
{
   if(!UseVolFilter) return true;
   if(VolAvgPeriod <= 0) return true;
   double vBreak = (double)iVolume(_Symbol, _Period, 1);
   double sum = 0;
   for(int k = 2; k < 2 + VolAvgPeriod; k++)
      sum += (double)iVolume(_Symbol, _Period, k);
   double avg = sum / VolAvgPeriod;
   if(avg <= 0) return false;
   return (vBreak > VolMult * avg);
}

//==================================================
// LENS 3: PROXY-CVD ORDER FLOW
//==================================================
// True delta needs tick bid/ask aggressor data not reliably available on gold
// CFDs, so the bar's own direction stands in for who won the bar:
//   close > open -> +volume (buying), close < open -> -volume (selling).
double SignedVol(int shift)
{
   double o = iOpen (_Symbol, _Period, shift);
   double c = iClose(_Symbol, _Period, shift);
   double v = (double)iVolume(_Symbol, _Period, shift);
   if(c > o) return  v;
   if(c < o) return -v;
   return 0.0;
}

// cvdNow  = signed-volume sum over bars shift 1 .. CVDlookback
// cvdPrev = signed-volume sum over bars shift 2 .. CVDlookback+1
void ComputeCVD(bool &bull, bool &bear, double &cvdNow)
{
   cvdNow = 0.0;
   double cvdPrev = 0.0;
   for(int k = 1; k <= CVDlookback;     k++) cvdNow  += SignedVol(k);
   for(int k = 2; k <= CVDlookback + 1; k++) cvdPrev += SignedVol(k);
   if(!UseCVD) { bull = true; bear = true; return; }
   bull = (cvdNow > 0) && (!CVDrising || cvdNow > cvdPrev);
   bear = (cvdNow < 0) && (!CVDrising || cvdNow < cvdPrev);
}

//==================================================
// ATR stop distance (respects broker minimum stop)
//==================================================
bool GetATRStopDistance(double &slDist)
{
   double a[];
   ArraySetAsSeries(a, true);
   if(CopyBuffer(atrH, 0, 1, 1, a) < 1) return false;
   double atr = a[0];
   if(atr <= 0) return false;
   slDist = ATRmultSL * atr;
   double minStop = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;
   if(slDist < minStop) slDist = minStop;   // pad past broker minimum if too tight
   return (slDist > 0);
}

//--------------------------------------------------
double NormalizeVolume(double vol)
{
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minVol = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxVol = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   vol = MathFloor(vol / step) * step;
   if(vol < minVol) return 0;
   return MathMin(vol, maxVol);
}

//--------------------------------------------------
double CalcLot(double entry, double stop)
{
   double slDist = MathAbs(entry - stop);
   if(slDist <= 0) return 0;
   if(slDist > MaxSLPips * Pip()) return 0;
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickValue <= 0 || tickSize <= 0) return 0;
   double pointValue = tickValue / tickSize;
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minVol = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxVol = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double lot    = MathFloor((RiskDollars / (slDist * pointValue)) / step) * step;
   if(lot < minVol) return 0;
   return MathMin(lot, maxVol);
}

//--------------------------------------------------
void UpdateDailyLoss()
{
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   int today = t.year*10000 + t.mon*100 + t.day;
   if(today != StoredDay) StoredDay = today;

   t.hour = 0; t.min = 0; t.sec = 0;
   datetime dayStart = StructToTime(t);

   DailyLoss   = 0;
   DailyProfit = 0;
   HistorySelect(dayStart, TimeCurrent() + 1);
   for(int i = HistoryDealsTotal()-1; i >= 0; i--)
   {
      ulong ticket = HistoryDealGetTicket(i);
      double totalPnL = HistoryDealGetDouble(ticket, DEAL_PROFIT)
                      + HistoryDealGetDouble(ticket, DEAL_COMMISSION)
                      + HistoryDealGetDouble(ticket, DEAL_SWAP);
      if(DailyLossType == DAILY_LOSS_GROSS)
      {
         if(totalPnL < 0) DailyLoss   += MathAbs(totalPnL);
         else             DailyProfit += totalPnL;
      }
      else
      {
         DailyLoss += totalPnL;
      }
   }
   bool limitHit = (DailyLossType == DAILY_LOSS_GROSS)
                   ? (DailyLoss >= MaxDailyLossDollars)
                   : (DailyLoss <= -MaxDailyLossDollars);
   if(limitHit) CooldownUntil = TimeCurrent() + 86400;
}

//--------------------------------------------------
void ManagePositions()
{
   if(BEatRR <= 0) return;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      double entry  = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSL  = PositionGetDouble(POSITION_SL);
      double curTP  = PositionGetDouble(POSITION_TP);
      double volume = PositionGetDouble(POSITION_VOLUME);
      ENUM_POSITION_TYPE pType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);

      if(pType == POSITION_TYPE_BUY)
      {
         double slDist = entry - curSL;
         if(slDist <= 0) continue;
         if(SymbolInfoDouble(_Symbol, SYMBOL_BID) < entry + slDist * BEatRR) continue;
         if(PartialClosePct > 0 && PartialClosePct < 100)
         {
            double closeVol = NormalizeVolume(volume * PartialClosePct / 100.0);
            if(closeVol > 0) trade.PositionClosePartial(ticket, closeVol);
         }
         if(PositionSelectByTicket(ticket))
            trade.PositionModify(ticket, entry, curTP);
      }
      else if(pType == POSITION_TYPE_SELL)
      {
         double slDist = curSL - entry;
         if(slDist <= 0) continue;
         if(SymbolInfoDouble(_Symbol, SYMBOL_ASK) > entry - slDist * BEatRR) continue;
         if(PartialClosePct > 0 && PartialClosePct < 100)
         {
            double closeVol = NormalizeVolume(volume * PartialClosePct / 100.0);
            if(closeVol > 0) trade.PositionClosePartial(ticket, closeVol);
         }
         if(PositionSelectByTicket(ticket))
            trade.PositionModify(ticket, entry, curTP);
      }
   }
}

//--------------------------------------------------
// Close profitable trades that have been open >= MaxTradeDurationHours.
// Trades in loss are left untouched (SL handles those).
void CloseTimedOutTrades()
{
   if(MaxTradeDurationHours <= 0) return;
   datetime limitSeconds = (datetime)(MaxTradeDurationHours * 3600.0);
   datetime now          = TimeCurrent();
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      datetime openTime = (datetime)PositionGetInteger(POSITION_TIME);
      if((now - openTime) < limitSeconds) continue;          // not old enough yet
      if(PositionGetDouble(POSITION_PROFIT) <= 0) continue;  // only close if in profit
      trade.PositionClose(ticket);
   }
}

//--------------------------------------------------
int CountOpenTrades()
{
   int count = 0;
   for(int i = 0; i < PositionsTotal(); i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      // Exclude trades where break-even has been triggered (SL moved to entry)
      if(BEatRR > 0)
      {
         double entry = PositionGetDouble(POSITION_PRICE_OPEN);
         double curSL = PositionGetDouble(POSITION_SL);
         if(MathAbs(curSL - entry) <= _Point) continue;
      }
      count++;
   }
   return count;
}

//--------------------------------------------------
bool IsBlockedISTTime()
{
   if(!BlockIST_3to5) return false;
   datetime istTime = TimeGMT() + 19800; // UTC +5:30
   MqlDateTime t;
   TimeToStruct(istTime, t);
   int mins = t.hour * 60 + t.min;
   return (mins >= 180 && mins < 300);
}

//--------------------------------------------------
string TrimStr(string s)
{
   StringTrimLeft(s);
   StringTrimRight(s);
   return s;
}

//--------------------------------------------------
bool IsUSDNewsTime()
{
   if(!BlockUSDNews) return false;
   string list = TrimStr(USDNewsTimes);
   if(list == "") return false;
   datetime now = TimeCurrent();
   string parts[];
   int n = StringSplit(list, ';', parts);
   if(n <= 0) return false;
   for(int i = 0; i < n; i++)
   {
      string ts = TrimStr(parts[i]);
      if(ts == "") continue;
      datetime newsTime = (datetime)StringToTime(ts);
      if(newsTime <= 0) continue;
      if(now >= (newsTime - 1800) && now <= (newsTime + 1800)) return true;
   }
   return false;
}

//--------------------------------------------------
void CloseOppositePositions(ENUM_POSITION_TYPE typeToClose)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE) == typeToClose)
         trade.PositionClose(ticket);
   }
}

//--------------------------------------------------
// MAE / MFE tracking
//--------------------------------------------------
void AddTrackedTrade(ulong ticket, ENUM_POSITION_TYPE ptype,
                     double entryPrice, double sl, double tp, double lot,
                     bool bull, double fast, double slow, double cvd)
{
   int n = g_TrackCount;
   ArrayResize(g_Tickets,    n+1);
   ArrayResize(g_MinPrice,   n+1);
   ArrayResize(g_MaxPrice,   n+1);
   ArrayResize(g_EntryTime,  n+1);
   ArrayResize(g_EntryPrice, n+1);
   ArrayResize(g_PosType,    n+1);
   ArrayResize(g_EntrySL,    n+1);
   ArrayResize(g_EntryTP,    n+1);
   ArrayResize(g_EntryLot,   n+1);
   ArrayResize(g_EntryFast,  n+1);
   ArrayResize(g_EntrySlow,  n+1);
   ArrayResize(g_EntryCVD,   n+1);
   ArrayResize(g_EntryBull,  n+1);
   g_Tickets[n]    = ticket;
   g_MinPrice[n]   = entryPrice;
   g_MaxPrice[n]   = entryPrice;
   g_EntryTime[n]  = TimeCurrent();
   g_EntryPrice[n] = entryPrice;
   g_PosType[n]    = ptype;
   g_EntrySL[n]    = sl;
   g_EntryTP[n]    = tp;
   g_EntryLot[n]   = lot;
   g_EntryFast[n]  = fast;
   g_EntrySlow[n]  = slow;
   g_EntryCVD[n]   = cvd;
   g_EntryBull[n]  = bull;
   g_TrackCount++;
}

//--------------------------------------------------
void RemoveTrackedTrade(int idx)
{
   int last = g_TrackCount - 1;
   g_Tickets[idx]    = g_Tickets[last];
   g_MinPrice[idx]   = g_MinPrice[last];
   g_MaxPrice[idx]   = g_MaxPrice[last];
   g_EntryTime[idx]  = g_EntryTime[last];
   g_EntryPrice[idx] = g_EntryPrice[last];
   g_PosType[idx]    = g_PosType[last];
   g_EntrySL[idx]    = g_EntrySL[last];
   g_EntryTP[idx]    = g_EntryTP[last];
   g_EntryLot[idx]   = g_EntryLot[last];
   g_EntryFast[idx]  = g_EntryFast[last];
   g_EntrySlow[idx]  = g_EntrySlow[last];
   g_EntryCVD[idx]   = g_EntryCVD[last];
   g_EntryBull[idx]  = g_EntryBull[last];
   g_TrackCount--;
   ArrayResize(g_Tickets,    g_TrackCount);
   ArrayResize(g_MinPrice,   g_TrackCount);
   ArrayResize(g_MaxPrice,   g_TrackCount);
   ArrayResize(g_EntryTime,  g_TrackCount);
   ArrayResize(g_EntryPrice, g_TrackCount);
   ArrayResize(g_PosType,    g_TrackCount);
   ArrayResize(g_EntrySL,    g_TrackCount);
   ArrayResize(g_EntryTP,    g_TrackCount);
   ArrayResize(g_EntryLot,   g_TrackCount);
   ArrayResize(g_EntryFast,  g_TrackCount);
   ArrayResize(g_EntrySlow,  g_TrackCount);
   ArrayResize(g_EntryCVD,   g_TrackCount);
   ArrayResize(g_EntryBull,  g_TrackCount);
}

//--------------------------------------------------
void UpdateMAEMFE()
{
   if(!EnableLogging || g_TrackCount == 0) return;
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   for(int i = 0; i < g_TrackCount; i++)
   {
      if(bid < g_MinPrice[i]) g_MinPrice[i] = bid;
      if(bid > g_MaxPrice[i]) g_MaxPrice[i] = bid;
   }
}

//--------------------------------------------------
void CheckAndLogClosedTrades()
{
   if(!EnableLogging || g_TrackCount == 0) return;
   for(int i = g_TrackCount - 1; i >= 0; i--)
   {
      if(PositionSelectByTicket(g_Tickets[i])) continue;  // still open

      double   closePrice  = 0;
      double   profit      = 0;
      datetime closeTime   = 0;
      string   closeReason = "Unknown";

      HistorySelect(g_EntryTime[i], TimeCurrent() + 1);
      for(int d = 0; d < HistoryDealsTotal(); d++)
      {
         ulong dticket = HistoryDealGetTicket(d);
         if((ulong)HistoryDealGetInteger(dticket, DEAL_POSITION_ID) != g_Tickets[i]) continue;
         if(HistoryDealGetInteger(dticket, DEAL_ENTRY) != DEAL_ENTRY_OUT) continue;
         closePrice = HistoryDealGetDouble (dticket, DEAL_PRICE);
         profit     = HistoryDealGetDouble (dticket, DEAL_PROFIT);
         closeTime  = (datetime)HistoryDealGetInteger(dticket, DEAL_TIME);
         int reason = (int)HistoryDealGetInteger(dticket, DEAL_REASON);
         if     (reason == DEAL_REASON_SL)     closeReason = "SL";
         else if(reason == DEAL_REASON_TP)     closeReason = "TP";
         else if(reason == DEAL_REASON_EXPERT) closeReason = "EA_Close";
         else                                  closeReason = "Other";
         break;
      }

      double pip      = Pip();
      double entryP   = g_EntryPrice[i];
      double mae_pips = 0, mfe_pips = 0;
      if(g_PosType[i] == POSITION_TYPE_BUY)
      {
         mae_pips = (entryP - g_MinPrice[i]) / pip;
         mfe_pips = (g_MaxPrice[i] - entryP) / pip;
      }
      else
      {
         mae_pips = (g_MaxPrice[i] - entryP) / pip;
         mfe_pips = (entryP - g_MinPrice[i]) / pip;
      }
      if(mae_pips < 0) mae_pips = 0;
      if(mfe_pips < 0) mfe_pips = 0;

      string direction = (g_PosType[i] == POSITION_TYPE_BUY) ? "BUY" : "SELL";
      string trend     = g_EntryBull[i] ? "BULL" : "BEAR";
      string result    = (profit >= 0) ? "WIN" : "LOSS";

      PrintFormat("[TRADE] #%I64u | %s | %s | Entry:%.5f Close:%.5f | SL:%.5f TP:%.5f | Lot:%.2f | P&L:$%.2f | MAE:%.1f pips | MFE:%.1f pips | Reason:%s | Trend:%s | EMAfast:%.2f EMAslow:%.2f CVD:%.2f",
         g_Tickets[i], direction, result,
         entryP, closePrice, g_EntrySL[i], g_EntryTP[i],
         g_EntryLot[i], profit, mae_pips, mfe_pips,
         closeReason, trend, g_EntryFast[i], g_EntrySlow[i], g_EntryCVD[i]);

      if(g_LogFile != INVALID_HANDLE)
      {
         string row = StringFormat(
            "%I64u,%s,%s,%s,%s,%.5f,%.5f,%.5f,%.5f,%.2f,%.2f,%.1f,%.1f,%s,%s,%.2f,%.2f,%.2f\n",
            g_Tickets[i], direction, result,
            TimeToString(g_EntryTime[i], TIME_DATE|TIME_MINUTES),
            TimeToString(closeTime,      TIME_DATE|TIME_MINUTES),
            entryP, closePrice, g_EntrySL[i], g_EntryTP[i],
            g_EntryLot[i], profit, mae_pips, mfe_pips,
            closeReason, trend, g_EntryFast[i], g_EntrySlow[i], g_EntryCVD[i]);
         FileWriteString(g_LogFile, row);
         FileFlush(g_LogFile);
      }

      RemoveTrackedTrade(i);
   }
}

//--------------------------------------------------
void OnTick()
{
   ManagePositions();         // break-even + partial close (every tick)
   CloseTimedOutTrades();     // time-based profit exit (every tick)
   UpdateMAEMFE();            // track running min/max price (every tick)
   CheckAndLogClosedTrades(); // detect closes + log to CSV (every tick)

   // New-bar gate - entry logic runs once per closed bar only
   datetime barTime = iTime(_Symbol, _Period, 0);
   if(barTime == lastBarTime) return;
   lastBarTime = barTime;

   UpdateDailyLoss();
   if(TimeCurrent() < CooldownUntil) return;
   if(IsBlockedISTTime()) return;
   if(IsUSDNewsTime())    return;
   if(MaxSpreadPoints > 0 && (int)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) > MaxSpreadPoints) return;
   if(CountOpenTrades() >= MaxOpenTrades) return;

   // ---- THREE-LENS CONFLUENCE (all on the chart timeframe) ----
   // Lens 1: trend ribbon
   double emaF0, emaF1, emaS0;
   if(!GetRibbon(emaF0, emaF1, emaS0)) return;
   bool trendBull = (emaF0 > emaS0) && (!UseSlope || emaF0 > emaF1);
   bool trendBear = (emaF0 < emaS0) && (!UseSlope || emaF0 < emaF1);

   // Lens 2: breakout + volume
   bool upBreak = false, downBreak = false;
   if(!ComputeBreakout(upBreak, downBreak)) return;
   bool volOK = ComputeVolOK();

   // Lens 3: order flow
   bool cvdBull = false, cvdBear = false;
   double cvdNow = 0.0;
   ComputeCVD(cvdBull, cvdBear, cvdNow);

   // Strict AND
   bool longSignal  = trendBull && upBreak   && volOK && cvdBull;
   bool shortSignal = trendBear && downBreak && volOK && cvdBear;
   if(!longSignal && !shortSignal) return;

   // ATR stop distance (1R)
   double slDist = 0;
   if(!GetATRStopDistance(slDist)) return;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   // BUY
   if(longSignal)
   {
      if(CloseOnDirectionFlip) CloseOppositePositions(POSITION_TYPE_SELL);
      if(CountOpenTrades() < MaxOpenTrades)
      {
         double sl  = ask - slDist;
         double lot = CalcLot(ask, sl);
         double tp  = ask + (ask - sl) * RR2;
         if(lot > 0 && trade.Buy(lot, _Symbol, ask, sl, tp))
         {
            if(EnableLogging)
               AddTrackedTrade(trade.ResultOrder(), POSITION_TYPE_BUY,
                               ask, sl, tp, lot, true, emaF0, emaS0, cvdNow);
         }
      }
   }
   // SELL
   else if(shortSignal)
   {
      if(CloseOnDirectionFlip) CloseOppositePositions(POSITION_TYPE_BUY);
      if(CountOpenTrades() < MaxOpenTrades)
      {
         double sl  = bid + slDist;
         double lot = CalcLot(bid, sl);
         double tp  = bid - (sl - bid) * RR2;
         if(lot > 0 && trade.Sell(lot, _Symbol, bid, sl, tp))
         {
            if(EnableLogging)
               AddTrackedTrade(trade.ResultOrder(), POSITION_TYPE_SELL,
                               bid, sl, tp, lot, false, emaF0, emaS0, cvdNow);
         }
      }
   }
}
