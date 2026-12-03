// XAU/USD historical simulation and read-only demo chart observations.
#property strict
#property version "8.00"

enum VirtualDeposit { Five_USD=5, Ten_USD=10, Twenty_USD=20, Fifty_USD=50, Hundred_USD=100 };
input group "Virtual research"
input VirtualDeposit StartingCash=Ten_USD;
enum ScalpStudy { AdaptiveMomentum, ChannelBreakout, RangeReentry, AdaptiveBlend, MovingAverageCross };
input ScalpStudy Strategy=AdaptiveMomentum; // Strategy Tester experiment
input bool DemoPopupAlerts=true;           // Desktop alerts on the demo chart
input group "Position limits"
input int BatchSize=6;                     // Position cap below $20
input int BatchSizeFrom20=8;               // Position cap from $20 through $50
input int BatchSizeAbove50=12;             // Position cap above $50 through $100
input int BatchSizeAbove100=16;            // Position cap above $100
input group "Execution assumptions"
input int EntryDelayMs=0;                   // First eligible later quote within the signal minute
input double RoundTripFeePerLotUSD=0.0;   // Set to match the test contract
input int SlippageTicksPerSide=1;

const double GoalUSD=500.0;
input group "Sizing experiment"
input bool FixedStartingBudget=false;       // Freeze starting tier and cap
input double StudyRiskPercent=1.0;        // Historical batch sizing assumption (%)
const int MaxHoldingSeconds=300;
const double milestones[]={10.0,20.0,40.0,80.0,100.0,500.0};
struct PaperPosition
{
   int side;
   double entry, stop, trail, initialRisk, reservedMargin;
   double entrySpread, peakNet;
   long openedMs;
};
PaperPosition book[24];
int used=0, closed=0, nextMilestone=0, riskSkips=0, marginSkips=0;
double cash, lot, contractSize, tickSize, peakEquity, maxDrawdownPct=0;
int losingExits=0;
long pauseUntilMs=0;
datetime seenBar=0;
bool goalLocked=false;
double fastAccuracy=0.5, slowAccuracy=0.5;
int previousFast=0, previousSlow=0, signalSide=0;
double trailDistance=0;
string status="Waiting for completed M1 and M5 candles";
MqlTick latest;
double closedGains=0,closedLosses=0,batchStartCash=0,batchPlannedLoss=0;
double lastBatchPlan=0,lastBatchResult=0,worstBatchLoss=0;
int plannedCount=0,finishedBatches=0;
// Per-run measurements of the private virtual ledger. Monetary values are USD.
int winningTrades=0, losingTrades=0, lossStreak=0, longestLossStreak=0;
double spreadPaid=0, slippagePaid=0, feesPaid=0, midpointGrossGains=0;
double worstTradeLoss=0, worstGiveback=0, worstStopShortfall=0;
int stopExits=0;
double maxDrawdownUSD=0, maxBelowStart=0, worstFloatingLoss=0;
double peakNotional=0, peakReservedMargin=0;
int peakPositions=0;
bool equityDepleted=false;
long peakTimeMs=0, lastMetricsMs=0, longestRecoveryMs=0;
bool underwater=false;
int observedDays=0, completedReturns=0;
long observedDay=-1, lastDashboardSecond=-1;
double lastDayEquity=0, previousDayClose=0, returnMean=0, returnM2=0, downsideSum=0;
const int profitLevelsCents[]={3,30,50};
int tradeHits[3],batchHits[3];

// Compare at the same USD cent precision used on the dashboard.
void CountProfitLevels(const double net,int &hits[])
{
   long cents=(long)MathRound(net*100.0);
   for(int i=0;i<ArraySize(profitLevelsCents);i++)
      if(cents>profitLevelsCents[i]) hits[i]++;
}

string ProfitSummary()
{
   return StringFormat("Net above $0.03 / $0.30 / $0.50 (to cents)\nTrades %d / %d / %d of %d   Batches %d / %d / %d of %d",
                       tradeHits[0],tradeHits[1],tradeHits[2],closed,
                       batchHits[0],batchHits[1],batchHits[2],finishedBatches);
}

int priorVotes[3];
double modelWeights[3]={0.5,0.5,0.5};
bool demoObserver=false, chartStyled=false;
long originalBackground=0,originalForeground=0;

void GreenChart()
{
   if(!demoObserver && !MQLInfoInteger(MQL_VISUAL_MODE)) return;
   if(!ChartGetInteger(0,CHART_COLOR_BACKGROUND,0,originalBackground) ||
      !ChartGetInteger(0,CHART_COLOR_FOREGROUND,0,originalForeground)) return;
   ChartSetInteger(0,CHART_COLOR_BACKGROUND,clrDarkGreen);
   ChartSetInteger(0,CHART_COLOR_FOREGROUND,clrWhite);
   chartStyled=true;
   ChartRedraw();
}

datetime lastScanBar=0;
int previousCondition=-1;

string marketLine="Waiting for completed M1 candles";
string newsLine="Waiting for MT5 economic calendar";

void DisplayMonitor()
{
   Comment(StringFormat("XAU/USD  |  DEMO MARKET MONITOR\n%s\n%s",marketLine,newsLine));
}

// Query dated releases only; all economic calendar timestamps are in broker time.
void OnTimer()
{
   if(!demoObserver) return;
   datetime now=TimeTradeServer();
   MqlCalendarValue releases[];
   int count=-1;
   if(now>0) count=CalendarValueHistory(releases,now,now+86400,NULL,"USD");
   datetime nearest=0;
   string title="";
   bool incomplete=(count<0);
   for(int i=0;i<count;i++)
   {
      datetime when=releases[i].time;
      if(when<now || (nearest!=0 && when>=nearest)) continue;
      MqlCalendarEvent event;
      if(!CalendarEventById(releases[i].event_id,event))
      {
         incomplete=true;
         continue;
      }
      if(event.importance!=CALENDAR_IMPORTANCE_HIGH || event.time_mode!=CALENDAR_TIMEMODE_DATETIME) continue;
      nearest=when;
      title=event.name;
   }
   if(incomplete) newsLine="USD news calendar unavailable or incomplete";
   else if(nearest==0) newsLine="No timed high-impact USD release listed in the next 24 hours";
   else newsLine=StringFormat("Next high-impact USD release: %s | %s broker time",title,TimeToString(nearest,TIME_DATE|TIME_MINUTES));
   DisplayMonitor();
}

long pendingEntryMs=0;
datetime pendingMinute=0;
bool runReady=false;

void ResetResearch()
{
   runReady=false;
   MqlTick empty={};
   latest=empty;
   used=0; closed=0; nextMilestone=0; riskSkips=0; marginSkips=0;
   peakEquity=0; maxDrawdownPct=0; losingExits=0; pauseUntilMs=0;
   seenBar=0; goalLocked=false; fastAccuracy=0.5; slowAccuracy=0.5;
   previousFast=0; previousSlow=0; signalSide=0; trailDistance=0;
   closedGains=0; closedLosses=0; batchStartCash=0; batchPlannedLoss=0;
   lastBatchPlan=0; lastBatchResult=0; worstBatchLoss=0; plannedCount=0; finishedBatches=0;
   winningTrades=0; losingTrades=0; lossStreak=0; longestLossStreak=0;
   spreadPaid=0; slippagePaid=0; feesPaid=0; midpointGrossGains=0;
   worstTradeLoss=0; worstGiveback=0; worstStopShortfall=0; stopExits=0;
   maxDrawdownUSD=0; maxBelowStart=0; worstFloatingLoss=0;
   peakNotional=0; peakReservedMargin=0; peakPositions=0; equityDepleted=false;
   peakTimeMs=0; lastMetricsMs=0; longestRecoveryMs=0; underwater=false;
   observedDays=0; completedReturns=0; observedDay=-1; lastDashboardSecond=-1;
   lastDayEquity=0; previousDayClose=0; returnMean=0; returnM2=0; downsideSum=0;
   pendingEntryMs=0; pendingMinute=0; lastScanBar=0; previousCondition=-1;
   status="Waiting for completed M1 and M5 candles";
   for(int i=0;i<3;i++)
   {
      priorVotes[i]=0; modelWeights[i]=0.5; tradeHits[i]=0; batchHits[i]=0;
   }
}

int OnInit()
{
   ResetResearch();
   demoObserver=!MQLInfoInteger(MQL_TESTER);
   if(demoObserver && AccountInfoInteger(ACCOUNT_TRADE_MODE)!=ACCOUNT_TRADE_MODE_DEMO)
   {
      Print("Use the MT5 Strategy Tester, or a demo chart for market observations.");
      return INIT_FAILED;
   }
   if((_Period!=PERIOD_M1 && _Period!=PERIOD_M5 && _Period!=PERIOD_M15 && _Period!=PERIOD_H1) ||
      SymbolInfoString(_Symbol,SYMBOL_CURRENCY_BASE)!="XAU" ||
      SymbolInfoString(_Symbol,SYMBOL_CURRENCY_PROFIT)!="USD")
   {
      Print("Select a gold/USD chart on M1, M5, M15 or H1.");
      return INIT_FAILED;
   }
   if(demoObserver)
   {
      GreenChart();
      runReady=true;
      if(!EventSetTimer(60)) newsLine="USD news calendar timer unavailable";
      DisplayMonitor();
      return INIT_SUCCEEDED;
   }
   if(AccountInfoString(ACCOUNT_CURRENCY)!="USD")
   {
      Print("Select USD as the tester currency.");
      return INIT_FAILED;
   }
   lot=SymbolInfoDouble(_Symbol,SYMBOL_VOLUME_MIN);
   contractSize=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_CONTRACT_SIZE);
   tickSize=SymbolInfoDouble(_Symbol,SYMBOL_TRADE_TICK_SIZE);
   if(!MathIsValidNumber(lot) || !MathIsValidNumber(contractSize) || !MathIsValidNumber(tickSize) ||
      !MathIsValidNumber(StudyRiskPercent) || !MathIsValidNumber(RoundTripFeePerLotUSD) ||
      EntryDelayMs<0 || EntryDelayMs>=60000 || (int)Strategy<0 || (int)Strategy>4 || lot<=0 || contractSize<=0 || tickSize<=0 ||
      StudyRiskPercent<=0 || StudyRiskPercent>100 || BatchSize<1 || BatchSize>6 ||
      BatchSizeFrom20<=BatchSize || BatchSizeFrom20>BatchSizeAbove50 ||
      BatchSizeAbove50<10 || BatchSizeAbove50>15 || BatchSizeAbove100<15 || BatchSizeAbove100>ArraySize(book) || RoundTripFeePerLotUSD<0 || SlippageTicksPerSide<0)
      return INIT_PARAMETERS_INCORRECT;
   GreenChart();
   cash=(double)StartingCash;
   peakEquity=cash;
   runReady=true;
   PrintFormat("Virtual research | %s | minimum lot %.6f | contract %.6f | tick %.8f | fee/lot %.4f | slip %d ticks/side | entry delay %d ms",
               _Symbol,lot,contractSize,tickSize,RoundTripFeePerLotUSD,SlippageTicksPerSide,EntryDelayMs);
   while(nextMilestone<ArraySize(milestones) && cash>=milestones[nextMilestone])
      nextMilestone++;
   return INIT_SUCCEEDED;
}

int Direction(const double change)
{
   if(change>0) return 1;
   if(change<0) return -1;
   return 0;
}

bool ValidBar(const MqlRates &bar)
{
   return MathIsValidNumber(bar.open) && MathIsValidNumber(bar.close) &&
          MathIsValidNumber(bar.high) && MathIsValidNumber(bar.low) &&
          bar.low>0 && bar.low<=MathMin(bar.open,bar.close) && bar.high>=MathMax(bar.open,bar.close);
}

// Use the most recently closed M1 bar and the twelve bars preceding it.
bool ReadWindow(const datetime current,MqlRates &bars[])
{
   if(CopyRates(_Symbol,PERIOD_M1,1,13,bars)!=13) return false;
   for(int i=0;i<13;i++)
      if(!ValidBar(bars[i]) || bars[i].time!=current-(13-i)*60) return false;
   return true;
}

void ScanDemo(const MqlTick &q)
{
   datetime current=iTime(_Symbol,PERIOD_M1,0);
   if(current==0 || current==lastScanBar) return;
   MqlRates bars[13];
   if(!ReadWindow(current,bars))
   {
      marketLine="Waiting for 13 consecutive closed M1 candles";
      DisplayMonitor();
      return;
   }
   if(current!=lastScanBar+60) previousCondition=-1;
   lastScanBar=current;
   double totalRange=0, totalSpread=0;
   int spreadSamples=0;
   for(int i=0;i<12;i++)
   {
      totalRange+=bars[i].high-bars[i].low;
      if(bars[i].spread>0)
      {
         totalSpread+=bars[i].spread;
         spreadSamples++;
      }
   }
   double range=bars[12].high-bars[12].low;
   double spread=(q.ask-q.bid)/_Point;
   bool rangeKnown=totalRange>0;
   bool spreadKnown=spreadSamples==12;
   bool highRange=rangeKnown && range>2.0*totalRange/12;
   bool wideSpread=spreadKnown && spread>2.0*totalSpread/12;
   int condition=(highRange ? 1 : 0)+(wideSpread ? 2 : 0);
   string message=StringFormat("%s | M1 range %.2f USD (%s) | spread %.1f points (%s)",
         _Symbol,range,(!rangeKnown ? "no baseline" : (highRange ? "elevated" : "usual")),
         spread,(!spreadKnown ? "no baseline" : (wideSpread ? "wide" : "usual")));
   marketLine=message;
   DisplayMonitor();
   if(condition!=previousCondition)
   {
      Print(message);
      if(DemoPopupAlerts) Alert(message);
   }
   previousCondition=condition;
}

int ChannelSignal(const ScalpStudy study,const MqlRates &bars[],const int fiveMinuteSide)
{
   double upper=bars[0].high, lower=bars[0].low;
   for(int i=1;i<12;i++)
   {
      upper=MathMax(upper,bars[i].high);
      lower=MathMin(lower,bars[i].low);
   }
   if(upper<=lower) return 0;
   MqlRates last=bars[12];
   if(study==ChannelBreakout)
   {
      if(last.close>upper && fiveMinuteSide>0) return 1;
      if(last.close<lower && fiveMinuteSide<0) return -1;
   }
   else if(last.close>lower && last.close<upper)
   {
      if(last.low<lower && last.high<=upper && last.close>last.open) return 1;
      if(last.high>upper && last.low>=lower && last.close<last.open) return -1;
   }
   return 0;
}

// Research comparison: 6- and 24-bar simple averages on completed M5
// closes. A crossover can trigger once, during the next M5 bar's first minute.
int MovingAverageSignal(const datetime current)
{
   if(current%300!=0) return 0;
   MqlRates bars[25];
   if(CopyRates(_Symbol,PERIOD_M5,1,25,bars)!=25) return 0;
   double slow=0, fast=0;
   for(int i=0;i<25;i++)
   {
      if(!ValidBar(bars[i]) || bars[i].time!=current-(25-i)*300) return 0;
      if(i>=1) slow+=bars[i].close;
      if(i>=19) fast+=bars[i].close;
   }
   // The two averages are equal when four times the six-bar sum
   // equals the twenty-four-bar sum.
   double previous=4*(fast-bars[24].close+bars[18].close)
                  -(slow-bars[24].close+bars[0].close);
   double latestDifference=4*fast-slow;
   double tolerance=tickSize*1e-6;
   if(previous<=tolerance && latestDifference>tolerance) return 1;
   if(previous>=-tolerance && latestDifference< -tolerance) return -1;
   return 0;
}

// Each predictor votes with its last completed candle. Its weight learns from
// the direction of the subsequent M1 candle, only once that candle closes.
bool RefreshModel()
{
   datetime current=iTime(_Symbol,PERIOD_M1,0);
   if(current==0 || current==seenBar) return false;
   MqlRates bars[13],five[1];
   if(current!=latest.time-latest.time%60 || !ReadWindow(current,bars) ||
      CopyRates(_Symbol,PERIOD_M5,1,1,five)!=1 || !ValidBar(five[0]) ||
      five[0].time!=current-current%300-300)
   {
      signalSide=0;
      status="Waiting for synchronized M1 and M5 history";
      return false;
   }
   int actual=Direction(bars[12].close-bars[12].open);
   if(seenBar==bars[12].time && actual!=0)
   {
      if(previousFast!=0)
         fastAccuracy=0.9*fastAccuracy+0.1*(previousFast==actual ? 1.0 : 0.0);
      if(previousSlow!=0)
         slowAccuracy=0.9*slowAccuracy+0.1*(previousSlow==actual ? 1.0 : 0.0);
   }
   previousFast=actual;
   previousSlow=Direction(five[0].close-five[0].open);
   double vote=(fastAccuracy*previousFast+slowAccuracy*previousSlow)/
               (fastAccuracy+slowAccuracy+1e-12);
   signalSide=(MathAbs(vote)>=0.55 ? Direction(vote) : 0);
   // Average true range includes movement from the previous close.
   double sumRange=0;
   for(int i=1;i<13;i++)
      sumRange+=MathMax(bars[i].high,bars[i-1].close)-MathMin(bars[i].low,bars[i-1].close);
   trailDistance=MathMax(2*tickSize,sumRange/12.0);
   int votes[3];
   votes[0]=signalSide;
   votes[1]=ChannelSignal(ChannelBreakout,bars,previousSlow);
   votes[2]=ChannelSignal(RangeReentry,bars,previousSlow);
   double totalWeight=0,weightedVote=0;
   for(int i=0;i<3;i++)
   {
      if(seenBar==bars[12].time && priorVotes[i]!=0 && actual!=0)
         modelWeights[i]=0.9*modelWeights[i]+0.1*(priorVotes[i]==actual ? 1.0 : 0.0);
      priorVotes[i]=votes[i];
      if(votes[i]==0) continue;
      totalWeight+=modelWeights[i];
      weightedVote+=votes[i]*modelWeights[i];
   }
   if(Strategy==AdaptiveBlend)
      signalSide=(totalWeight>0 && MathAbs(weightedVote)>=0.55*totalWeight ? Direction(weightedVote) : 0);
   else if(Strategy==MovingAverageCross)
      signalSide=MovingAverageSignal(current);
   else
      signalSide=votes[(int)Strategy];
   seenBar=current;
   status=(signalSide==0 ? "Signal too weak" : "Signal ready");
   return true;
}

double ExitQuote(const int side,const MqlTick &q)
{
   return (side>0 ? q.bid : q.ask)-side*SlippageTicksPerSide*tickSize;
}

double NetValue(const PaperPosition &p,const MqlTick &q)
{
   return p.side*(ExitQuote(p.side,q)-p.entry)*contractSize*lot-RoundTripFeePerLotUSD*lot;
}

double Equity(const MqlTick &q)
{
   double value=cash;
   for(int i=0;i<used;i++) value+=NetValue(book[i],q);
   return value;
}

void CloseAt(const int index,const MqlTick &q)
{
   double net=NetValue(book[index],q);
   const double units=contractSize*lot;
   const double spreads=(book[index].entrySpread+q.ask-q.bid)*0.5*units;
   const double slippage=2.0*SlippageTicksPerSide*tickSize*units;
   const double fee=RoundTripFeePerLotUSD*lot;
   spreadPaid+=spreads;
   slippagePaid+=slippage;
   feesPaid+=fee;
   midpointGrossGains+=MathMax(0.0,net+spreads+slippage+fee);
   if(net>1e-9) winningTrades++;
   if(net< -1e-9)
   {
      losingTrades++;
      lossStreak++;
      if(lossStreak>longestLossStreak) longestLossStreak=lossStreak;
   }
   else lossStreak=0;
   worstTradeLoss=MathMax(worstTradeLoss,-net);
   if(book[index].peakNet>0)
      worstGiveback=MathMax(worstGiveback,book[index].peakNet-net);
   CountProfitLevels(net,tradeHits);
   cash+=net;
   closedGains+=MathMax(net,0.0);
   closedLosses+=MathMax(-net,0.0);
   used--;
   if(index!=used) book[index]=book[used];
   closed++;
   if(used==0)
   {
      finishedBatches++;
      lastBatchResult=cash-batchStartCash;
      CountProfitLevels(lastBatchResult,batchHits);
      lastBatchPlan=batchPlannedLoss;
      worstBatchLoss=MathMax(worstBatchLoss,-lastBatchResult);
   }
}

void CloseAll(const MqlTick &q)
{
   while(used>0) CloseAt(used-1,q);
}

void Trail(const MqlTick &q)
{
   for(int i=used-1;i>=0;i--)
   {
      int side=book[i].side;
      double mark=(side>0 ? q.bid : q.ask);
      book[i].peakNet=MathMax(book[i].peakNet,NetValue(book[i],q));
      bool crossedStop=(side*(mark-book[i].stop)<=0);
      if(crossedStop || q.time_msc-book[i].openedMs>=1000*MaxHoldingSeconds)
      {
         if(crossedStop)
         {
            double shortfall=side*(book[i].stop-ExitQuote(side,q))*contractSize*lot;
            worstStopShortfall=MathMax(worstStopShortfall,shortfall);
            stopExits++;
         }
         CloseAt(i,q);
      }
      else if(side*(mark-book[i].entry)>=book[i].trail)
      {
         double nextStop=mark-side*book[i].trail;
         if(side*(nextStop-book[i].stop)>0) book[i].stop=nextStop;
      }
   }
}

double BatchRiskBudget()
{
   double balance=(FixedStartingBudget ? MathMin(cash,(double)StartingCash) : cash);
   double base=MathMin(balance,10.0);
   if(balance>=100.0) base=balance;
   else if(balance>=80.0) base=80.0;
   else if(balance>=40.0) base=40.0;
   else if(balance>=20.0) base=20.0;
   return MathMax(0.0,base)*StudyRiskPercent/100.0;
}

int PositionCap()
{
   double balance=(FixedStartingBudget ? MathMin(cash,(double)StartingCash) : cash);
   if(balance>100.0) return BatchSizeAbove100;
   if(balance>50.0) return BatchSizeAbove50;
   return (balance>=20.0 ? BatchSizeFrom20 : BatchSize);
}

// Positions opened at one price often exit together. Score their combined
// realized result once per quote so one market move counts as one outcome.
void ReviewExits(const int closedBefore,const double balanceBefore,const long now)
{
   if(closedBefore==closed) return;
   double result=cash-balanceBefore;
   if(result>1e-9) losingExits=0;
   if(result< -1e-9)
   {
      losingExits++;
      if(losingExits>=2) pauseUntilMs=now+300000;
   }
}

double ReservedRisk()
{
   double total=0;
   for(int i=0;i<used;i++) total+=book[i].initialRisk;
   return total;
}

void OpenBatch(const MqlTick &q)
{
   plannedCount=0;
   if(signalSide==0 || used>=PositionCap() || cash<=0) return;
   if(q.time_msc<pauseUntilMs)
   {
      status="New entries paused after losses";
      return;
   }
   if(used>0 && book[0].side!=signalSide)
   {
      status="Managing existing positions during opposite signal";
      return;
   }
   double price=(signalSide>0 ? q.ask : q.bid)+signalSide*SlippageTicksPerSide*tickSize;
   double margin=0;
   ENUM_ORDER_TYPE kind=(signalSide>0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL);
   if(!OrderCalcMargin(kind,_Symbol,lot,price,margin) || !MathIsValidNumber(margin) || margin<=0)
   {
      status="Margin estimate unavailable";
      return;
   }
   PaperPosition p;
   p.side=signalSide;
   p.entry=price;
   p.entrySpread=q.ask-q.bid;
   p.peakNet=0;
   p.trail=MathMax(trailDistance,q.ask-q.bid+2*tickSize);
   p.stop=(signalSide>0 ? q.bid : q.ask)-signalSide*p.trail;
   double initialCost=-NetValue(p,q);
   double stopFill=p.stop-signalSide*SlippageTicksPerSide*tickSize;
   double lossPerPosition=signalSide*(price-stopFill)*contractSize*lot+RoundTripFeePerLotUSD*lot;
   if(!MathIsValidNumber(lossPerPosition) || lossPerPosition<=0 || !MathIsValidNumber(initialCost)) return;
   p.initialRisk=lossPerPosition;
   p.reservedMargin=margin;
   p.openedMs=q.time_msc;
   double committed=ReservedRisk();
   if(used>0) committed+=MathMax(0.0,batchStartCash-cash);
   double budget=BatchRiskBudget()-committed;
   double freeCash=MathMin(cash,Equity(q));
   for(int i=0;i<used;i++) freeCash-=book[i].reservedMargin;
   // Stagger fills across distinct M1 signals, allowing independent exits.
   int cap=PositionCap();
   int perSignal=(losingExits>0 ? 1 : (cap+1)/2);
   for(int count=1;count<=perSignal && used+count<=cap;count++)
   {
      if(count*lossPerPosition>budget)
      {
         if(plannedCount==0)
         {
            riskSkips++;
            status="Minimum volume exceeds the planned risk budget";
         }
         break;
      }
      if(count*(margin+initialCost)>freeCash)
      {
         if(plannedCount==0)
         {
            marginSkips++;
            status="Insufficient virtual margin for the minimum size";
         }
         break;
      }
      plannedCount=count;
   }
   if(plannedCount>0)
   {
      if(used==0)
      {
         batchStartCash=cash;
         batchPlannedLoss=0;
      }
      batchPlannedLoss=MathMax(batchPlannedLoss,committed+plannedCount*lossPerPosition);
      for(int i=0;i<plannedCount;i++) book[used++]=p;
      status="Virtual positions opened";
   }
}

void RecordMilestones()
{
   while(nextMilestone<ArraySize(milestones) && cash+1e-9>=milestones[nextMilestone])
   {
      PrintFormat("First reached $%.0f in closed virtual balance; cash $%.2f.",
                  milestones[nextMilestone],cash);
      nextMilestone++;
   }
}

void TrackDrawdown(const double equity)
{
   lastMetricsMs=latest.time_msc;
   if(peakTimeMs==0) peakTimeMs=lastMetricsMs;
   if(equity>=peakEquity)
   {
      if(underwater && lastMetricsMs-peakTimeMs>longestRecoveryMs)
         longestRecoveryMs=lastMetricsMs-peakTimeMs;
      underwater=false;
      peakEquity=equity;
      peakTimeMs=lastMetricsMs;
   }
   else underwater=true;
   double dd=peakEquity-equity;
   maxDrawdownUSD=MathMax(maxDrawdownUSD,dd);
   if(peakEquity>0) maxDrawdownPct=MathMax(maxDrawdownPct,100.0*dd/peakEquity);
   maxBelowStart=MathMax(maxBelowStart,(double)StartingCash-equity);
   worstFloatingLoss=MathMax(worstFloatingLoss,cash-equity);
   if(equity<=0) equityDepleted=true;

   // Close the preceding observed broker day when its successor is first seen.
   // The first and last partial-day returns are excluded.
   long day=(long)latest.time/86400;
   if(day!=observedDay)
   {
      if(observedDays>=2 && previousDayClose>0)
      {
         double change=lastDayEquity/previousDayClose-1.0;
         completedReturns++;
         double delta=change-returnMean;
         returnMean+=delta/completedReturns;
         returnM2+=delta*(change-returnMean);
         if(change<0) downsideSum+=change*change;
      }
      observedDays++;
      observedDay=day;
      previousDayClose=lastDayEquity;
   }
   lastDayEquity=equity;
}

void TrackExposure(const MqlTick &q)
{
   if(used==0) return;
   if(used>peakPositions) peakPositions=used;
   double notional=used*lot*contractSize*(q.ask+q.bid)*0.5;
   peakNotional=MathMax(peakNotional,notional);
   double margin=0;
   for(int i=0;i<used;i++) margin+=book[i].reservedMargin;
   peakReservedMargin=MathMax(peakReservedMargin,margin);
}

string MeasuredRatio(const double numerator,const double denominator)
{
   if(denominator<=0) return "n/a";
   return StringFormat("%.4f",numerator/denominator);
}

void ReportMetrics()
{
   double net=cash-(double)StartingCash;
   double friction=spreadPaid+slippagePaid+feesPaid;
   PrintFormat("Outcomes | closed %d | up %d | down %d | flat %d | observed days %d | trades/day %s | win rate percent %s",
               closed,winningTrades,losingTrades,closed-winningTrades-losingTrades,observedDays,
               MeasuredRatio(closed,observedDays),MeasuredRatio(100.0*winningTrades,closed));
   PrintFormat("Net results USD | net %.4f | winning sum %.4f | losing sum %.4f | mean win %s | mean loss %s | expectancy %s | profit factor %s",
               net,closedGains,-closedLosses,MeasuredRatio(closedGains,winningTrades),
               MeasuredRatio(-closedLosses,losingTrades),MeasuredRatio(net,closed),MeasuredRatio(closedGains,closedLosses));
   PrintFormat("Friction USD | spread %.4f | slippage %.4f | fees %.4f | midpoint winning sum %.4f | costs / midpoint winning sum percent %s",
               spreadPaid,slippagePaid,feesPaid,midpointGrossGains,MeasuredRatio(100.0*friction,midpointGrossGains));
   PrintFormat("Risk | below starting equity USD %.4f | peak drawdown USD %.4f | worst relative DD %.2f%% | recovery factor %s | longest completed recovery hours %.2f | current underwater hours %.2f | equity depleted %s",
               maxBelowStart,maxDrawdownUSD,maxDrawdownPct,MeasuredRatio(net,maxDrawdownUSD),longestRecoveryMs/3600000.0,
               (underwater ? (lastMetricsMs-peakTimeMs)/3600000.0 : 0.0),(equityDepleted ? "yes" : "no"));
   PrintFormat("Exposure | peak positions %d | peak gross midpoint notional USD %.4f | peak reserved margin USD %.4f | worst marked floating loss USD %.4f",
               peakPositions,peakNotional,peakReservedMargin,worstFloatingLoss);
   PrintFormat("Exits | longest losing trade streak %d | worst individual loss USD %.4f | worst giveback from a positive mark USD %.4f | stop exits %d | worst stop shortfall USD %.4f",
               longestLossStreak,worstTradeLoss,worstGiveback,stopExits,worstStopShortfall);
   double volatility=0, downside=0;
   if(completedReturns>=2)
   {
      volatility=MathSqrt(MathMax(0.0,returnM2/(completedReturns-1)));
      downside=MathSqrt(downsideSum/completedReturns);
   }
   PrintFormat("Observed daily returns | count %d | annualized Sharpe %s | annualized Sortino %s | 252 observations/year, zero hurdle",
               completedReturns,MeasuredRatio(MathSqrt(252.0)*returnMean,volatility),
               MeasuredRatio(MathSqrt(252.0)*returnMean,downside));
}

void OnTick()
{
   MqlTick q;
   if(!runReady || !SymbolInfoTick(_Symbol,q) || !MathIsValidNumber(q.bid) || !MathIsValidNumber(q.ask) ||
      q.bid<=0 || q.ask<q.bid || q.time_msc<=0 || q.time_msc/1000!=q.time || q.time_msc<latest.time_msc) return;
   if(!demoObserver && !MathIsValidNumber((q.ask+SlippageTicksPerSide*tickSize)*lot*contractSize*100.0)) return;
   if(q.time_msc==latest.time_msc && q.bid==latest.bid && q.ask==latest.ask && seenBar==q.time-q.time%60) return;
   if(demoObserver)
   {
      ScanDemo(q);
      return;
   }
   latest=q;
   if(goalLocked) return;
   datetime quoteMinute=q.time-q.time%60;
   bool fresh=(quoteMinute!=seenBar && RefreshModel());
   TrackExposure(q);
   int closedBefore=closed;
   double balanceBefore=cash;
   Trail(q);
   ReviewExits(closedBefore,balanceBefore,q.time_msc);
   double equity=Equity(q);
   TrackDrawdown(equity);
   if(used>0 && (equity+1e-9>=GoalUSD || equity<=0))
      CloseAll(q);
   RecordMilestones();
   goalLocked=(cash+1e-9>=GoalUSD && used==0);
   if(goalLocked) status="$500 virtual balance reached";
   else if(equityDepleted) status="Virtual equity depleted";
   else
   {
      if(fresh)
      {
         plannedCount=0;
         pendingMinute=quoteMinute;
         pendingEntryMs=(signalSide!=0 ? q.time_msc+EntryDelayMs : 0);
      }
      if(pendingMinute!=quoteMinute) pendingEntryMs=0;
      if(pendingEntryMs!=0 && q.time_msc>=pendingEntryMs)
      {
         pendingEntryMs=0;
         OpenBatch(q);
      }
   }
   equity=Equity(q);
   TrackDrawdown(equity);
   if(plannedCount>0 && fresh) TrackExposure(q);
   double target=GoalUSD;
   if(nextMilestone<ArraySize(milestones)) target=milestones[nextMilestone];
   if(MQLInfoInteger(MQL_VISUAL_MODE) && (q.time!=lastDashboardSecond || closedBefore!=closed || fresh || goalLocked))
   {
      lastDashboardSecond=q.time;
      string batchHistory="Awaiting first completed batch";
      if(finishedBatches>0)
         batchHistory=StringFormat("Last batch  |  planned loss $%.2f  |  actual P/L $%.2f",lastBatchPlan,lastBatchResult);
      Comment(StringFormat("XAU/USD   |   SCALPING SIMULATOR   |   %s\nStart $%.2f   Balance $%.2f   Equity $%.2f   Open P/L $%.2f\nClosed gains $%.2f   Closed losses $%.2f   Net $%.2f\nWin %% %s   Profit factor %s   Spread $%.4f   M1 average true range $%.4f\nOpen %d   Closed %d   Planned on latest check %d / %d\nBatch budget $%.2f   Reserved open risk $%.2f\n%s\nWorst batch loss $%.2f   Max drawdown %.2f%%   Milestone $%.0f\n%s\nFee $%.2f/lot round trip   Slip %d ticks/side\n%s",
              EnumToString(Strategy),(double)StartingCash,cash,equity,equity-cash,closedGains,closedLosses,
              cash-(double)StartingCash,MeasuredRatio(100.0*winningTrades,closed),MeasuredRatio(closedGains,closedLosses),
              q.ask-q.bid,trailDistance,used,closed,plannedCount,PositionCap(),BatchRiskBudget(),
              ReservedRisk(),batchHistory,worstBatchLoss,maxDrawdownPct,target,ProfitSummary(),RoundTripFeePerLotUSD,SlippageTicksPerSide,status));
   }
}

// MT5 calls OnTester before OnDeinit. Value any open virtual positions at
// their final executable quote, including the modeled exit costs.
double OnTester()
{
   if(latest.bid<=0) return 0.0;
   return Equity(latest)-(double)StartingCash;
}

void OnDeinit(const int reason)
{
   runReady=false;
   if(chartStyled)
   {
      chartStyled=false;
      ChartSetInteger(0,CHART_COLOR_BACKGROUND,originalBackground);
      ChartSetInteger(0,CHART_COLOR_FOREGROUND,originalForeground);
      ChartRedraw();
   }
   if(demoObserver)
   {
      EventKillTimer();
      Comment("");
      return;
   }
   if(latest.bid<=0) return;
   CloseAll(latest);
   RecordMilestones();
   ReportMetrics();
   Print(ProfitSummary());
   PrintFormat("Closed gains $%.2f; closed losses $%.2f; worst batch loss $%.2f.",closedGains,closedLosses,worstBatchLoss);
   PrintFormat("Gold scalp lab %s: final virtual cash $%.2f; closed positions %d; maximum equity drawdown %.2f%%; entries skipped for risk %d or margin %d; $500 goal %s.",
               EnumToString(Strategy),cash,closed,maxDrawdownPct,riskSkips,marginSkips,(cash+1e-9>=GoalUSD ? "reached" : "unreached"));
   Comment("");
}
