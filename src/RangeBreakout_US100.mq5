//+------------------------------------------------------------------+
//|                     RangeBreakout_US100.mq5                      |
//|           Expert Advisor — Nasdaq Range Breakout Strategy        |
//|                     Production Quality v1.40                     |
//|                                                                  |
//|  Lógica: Rango apertura NY → Breakout → Entrada → Gestión    |
//|  Activo : US100 / NAS100  |  Timeframe: M1                       |
//|                                                                  |
//|  v1.00 — Release inicial                                         |
//|  v1.10 — ENTRY_WICK + RiskUSD + prioridad de lotaje             |
//|  v1.30 — Horario por offset, 3 modos entrada, máquina estados    |
//|  v1.31 — Fix crítico: fórmula de lotaje (doble-división)         |
//|  v1.32 — Trailing por fases: BE@50% → Lock80%@TP → Trailing      |
//|  v1.33 — Umbrales de fase configurables como inputs (%)          |
//|  v1.34 — Cierre forzado robusto (reintentos); trailing %         |
//|  v1.35 — SL dinámico pre-BE: modo proporcional y trigger         |
//|  v1.40 — Interfaz gráfica en chart: niveles, fases y status      |
//+------------------------------------------------------------------+
#property copyright "Juan David Arbelaez"
#property link      "https://github.com/jdarbelaezm/range-breakout-ea"
#property version   "1.40"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\DealInfo.mqh>
#include <Trade\HistoryOrderInfo.mqh>

//=====================================================================
//  ENUMERACIONES  (deben declararse antes de los inputs)
//=====================================================================
enum ENUM_ENTRY_MODE
{
   ENTRY_CLOSE  = 0,  // Cierre de vela fuera del rango
   ENTRY_RETEST = 1,  // Mecha + Retest del nivel roto
   ENTRY_WICK   = 2   // Mecha que toca el nivel (sin esperar cierre)
};

enum ENUM_TP_MODE
{
   TP_RR1      = 0,   // TP 1:1 (riesgo = recompensa)
   TP_TRAILING = 1    // Trailing Stop (sin TP fijo)
};

// Estados internos de la máquina de estados para ENTRY_RETEST
enum ENUM_RETEST_STATE
{
   RS_IDLE              = 0,  // Sin breakout activo
   RS_WAIT_RETEST       = 1,  // 1ª ruptura detectada; esperando retroceso al rango
   RS_WAIT_SECOND_BREAK = 2   // Precio regresó al rango; esperando 2ª ruptura
};

// Modos del SL dinámico pre-breakeven (Fase 0)
enum ENUM_DYN_SL_MODE
{
   DYN_SL_OFF         = 0, // Desactivado — SL fijo en original hasta BE
   DYN_SL_PROPORTIONAL= 1, // Proporcional: por cada X% que sube el precio, SL sube X%·ratio
   DYN_SL_TRIGGER     = 2  // Disparo único: al llegar a TrigPct%, SL salta a MovePct%
};

//=====================================================================
//  INPUTS — TODOS OPTIMIZABLES
//=====================================================================

// --- Sesión y Horarios (hora New York) ---
input group "=== SESIÓN / HORARIOS (hora NY) ==="
// ⚠ IMPORTANTE: Todos los horarios se configuran en hora NEW YORK.
// El EA suma InpBrokerOffsetHrs para obtener la hora del servidor del broker.
// Ejemplo: broker UTC+3, NY en EDT (UTC-4) → offset = 7
//          broker UTC+3, NY en EST (UTC-5) → offset = 8
// Si tu broker opera en UTC+3 y ves un desfase de +3h, pon 7 (verano) u 8 (invierno).
input int    InpBrokerOffsetHrs = 7;   // Offset broker→NY (horas) — ajustar según broker
input int    InpRangeStartHour  = 9;   // Inicio del rango — Hora (NY)
input int    InpRangeStartMin   = 30;  // Inicio del rango — Minuto (NY)
input int    InpRangeEndHour    = 10;  // Fin del rango — Hora (NY)
input int    InpRangeEndMin     = 0;   // Fin del rango — Minuto (NY)
input int    InpCloseHour       = 15;  // Cierre forzado — Hora (NY)
input int    InpCloseMin        = 55;   // Cierre forzado — Minuto (NY)

// --- Modo de Entrada ---
input group "=== MODO DE ENTRADA ==="
input ENUM_ENTRY_MODE InpEntryMode = ENTRY_CLOSE; // Tipo de entrada

// --- Configuración del Retest (solo aplica en ENTRY_RETEST) ---
input group "=== CONFIGURACIÓN RETEST ==="
input int    InpRetestTolerancePts = 20;  // Tolerancia del retest (puntos)
input int    InpRetestTimeoutBars  = 30;  // Timeout sin retest (barras M1)

// --- Gestión de Riesgo ---
input group "=== GESTIÓN DE RIESGO ==="
// Prioridad de cálculo de lote:
//   1º InpFixedLots > 0  → lote fijo exacto
//   2º InpRiskUSD   > 0  → riesgo en USD por trade
//   3º InpRiskPercent> 0 → riesgo como % del balance
input double InpFixedLots       = 0.0;   // [1] Lotes fijos (0 = ignorar)
input double InpRiskUSD         = 0.0; // [2] Riesgo en USD por trade (0 = ignorar)
input double InpRiskPercent     = 1.0;   // [3] Riesgo como % del balance (fallback)
input ENUM_TP_MODE InpTPMode    = TP_RR1; // Modo de Take Profit

// --- Trailing Stop ---
input group "=== TRAILING STOP — EJECUCIÓN ==="
input bool   InpTrailingEnabled = false; // Activar sistema de trailing por fases
input double InpTrailStepPct    = 25.0;  // [Fase 3] Paso del trailing (% del recorrido Entry→TP virtual)
input int    InpTrailingStepPts = 5;     // [Fase 3] Movimiento mínimo del SL (puntos, guard anti-spam)

// --- Trailing Stop — Umbrales de fase (% del recorrido Entry→TP virtual) ---
input group "=== TRAILING STOP — FASES (% del recorrido) ==="
// Ejemplo con Entry=18000, SL=17800 → slDist=200 pts, TP virtual=18200
// InpTrailBEPct    = 50  → breakeven cuando precio llega a 18100 (50% de 200)
// InpTrailLockPct  = 100 → lock cuando precio llega a 18200 (100% = TP virtual)
// InpTrailLockAtPct= 80  → SL se pone en 18160 (entrada + 80% de 200)
input double InpTrailBEPct     = 50.0;  // [Fase 0→1] % del recorrido para poner SL en breakeven
input double InpTrailLockPct   = 100.0; // [Fase 1→2] % del recorrido para activar el lock
input double InpTrailLockAtPct = 80.0;  // [Fase 1→2] % del recorrido donde se coloca el SL al lockear

// --- SL Dinámico pre-breakeven (Fase 0) ---
input group "=== SL DINÁMICO — PRE BREAKEVEN (Fase 0) ==="
// Mueve el SL hacia BE antes de llegar al trigger de breakeven (InpTrailBEPct).
// Solo actúa mientras g_trailPhase == 0. Al llegar a InpTrailBEPct, cede el
// control a la lógica normal de fases.
//
// ▸ DYN_SL_OFF         → SL fijo en original hasta que BE se activa
// ▸ DYN_SL_PROPORTIONAL→ SL sigue al precio proporcionalmente:
//     Si precio avanza X%, SL sube X% × InpDynSLRatio hacia BE
//     Ratio=1.0: espejo perfecto (SL siempre a slDist del precio)
//     Ratio=0.5: SL sube la mitad de lo que sube el precio
// ▸ DYN_SL_TRIGGER     → Un solo paso fijo:
//     Al precio llegar a InpDynSLTrigPct%, SL salta a InpDynSLMovePct%
//     del recorrido desde el SL original hacia la entrada.
//     Ej: Trig=30%, Move=20% → cuando el precio llega al 30% del TP,
//         el SL sube el 20% del camino desde su posición original hacia entrada.
input ENUM_DYN_SL_MODE InpDynSLMode    = DYN_SL_OFF; // Modo SL dinámico pre-BE
input double           InpDynSLRatio   = 1.0;         // [PROPORCIONAL] Ratio (1.0=espejo, 0.5=mitad)
input double           InpDynSLTrigPct = 40.0;        // [TRIGGER] % del recorrido que activa el salto
input double           InpDynSLMovePct = 25.0;        // [TRIGGER] % del recorrido al que sube el SL

// --- Filtro de Tendencia (EMA) ---
input group "=== FILTRO TENDENCIA (EMA) ==="
input bool   InpEMAFilterOn     = false; // Activar filtro EMA
input int    InpEMAPeriod       = 200;   // Periodo de la EMA

// --- Filtro de Volatilidad (ATR) ---
input group "=== FILTRO VOLATILIDAD (ATR) ==="
input bool   InpATRFilterOn     = false; // Activar filtro ATR
input int    InpATRPeriod       = 14;    // Periodo del ATR
input double InpATRMinValue     = 0.0;   // Valor mínimo de ATR permitido

// --- Identificación ---
input group "=== IDENTIFICACIÓN ==="
input long   InpMagicNumber     = 123456; // Magic number (identifica las órdenes de este EA)

// --- Exportación ---
input group "=== EXPORTACIÓN DE RESULTADOS ==="
input bool   InpExportResults   = true;                    // Exportar resultados al terminar
input string InpFilePrefix      = "RangeBreakout_US100";   // Prefijo del nombre de archivos

// --- Interfaz Gráfica ---
input group "=== INTERFAZ GRÁFICA ==="
input bool   InpShowGUI         = true;   // Mostrar panel gráfico en el chart
input int    InpGUIPanelX       = 20;     // Panel: posición X (píxeles desde borde izq.)
input int    InpGUIPanelY       = 30;     // Panel: posición Y (píxeles desde borde sup.)

//=====================================================================
//  OBJETOS GLOBALES
//=====================================================================
CTrade        g_trade;
CPositionInfo g_pos;
CDealInfo     g_deal;

// Handles de indicadores
int g_emaHandle = INVALID_HANDLE;
int g_atrHandle = INVALID_HANDLE;

//=====================================================================
//  VARIABLES DE ESTADO DEL RANGO
//=====================================================================
double   g_rangeHigh   = 0.0;
double   g_rangeLow    = DBL_MAX;
bool     g_rangeActive = false;   // Estamos dentro de la ventana del rango
bool     g_rangeReady  = false;   // Rango ya calculado y listo
datetime g_lastBarTime = 0;

//=====================================================================
//  VARIABLES DE ESTADO DEL TRADE
//=====================================================================
bool                g_tradedToday     = false;  // Ya hubo un trade hoy
datetime            g_currentDay      = 0;       // Día activo (key de reset)

// ── Estado de la máquina para ENTRY_RETEST ───────────────────────
// Reemplaza: g_waitingRetest, g_retestIsLong, g_breakoutLong/Short,
//            g_retestBarCount (se conservan para compatibilidad interna)
ENUM_RETEST_STATE   g_retestState     = RS_IDLE; // Estado actual del retest
bool                g_retestDirLong   = false;   // true=long, false=short
int                 g_retestBarCount  = 0;        // Barras en estado no-IDLE

// ── Guardias anti-duplicado para ENTRY_WICK y ENTRY_CLOSE ────────
bool                g_breakoutLong    = false;   // BUY ya detectado hoy
bool                g_breakoutShort   = false;   // SELL ya detectado hoy

// ── Cierre forzado robusto ────────────────────────────────────────
// Una vez activado, se reintenta en CADA tick hasta que la posición
// quede efectivamente cerrada (evita que un fallo puntual deje el
// trade abierto en rollover y genere swap).
bool                g_forceCloseActive = false;

// ── Estado de la máquina de fases del Trailing Stop ──────────────
//
//  Fase 0 → HOLD      : Trade abierto, precio aún no llegó al 50% del TP virtual
//  Fase 1 → BREAKEVEN : Precio ≥ 50% → SL movido a precio de entrada
//  Fase 2 → LOCK_80   : Precio ≥ 100% (cruzó TP virtual) → SL al 80% del TP
//  Fase 3 → TRAILING  : De ahí en adelante trailing % por pasos (InpTrailStepPct)
//
//  g_trailEntry   : precio de apertura del trade (punto 0% de referencia)
//  g_trailOrigSL  : SL original al abrir (define la distancia de riesgo)
//  g_trailIsBuy   : dirección del trade abierto
//  g_trailPhase   : fase actual (0-3)
// ──────────────────────────────────────────────────────────────────
int    g_trailPhase   = 0;
double g_trailEntry   = 0.0;
double g_trailOrigSL  = 0.0;
bool   g_trailIsBuy   = false;

//=====================================================================
//  ESTADÍSTICAS PROPIAS (para exportación)
//=====================================================================
double   g_initBalance    = 0.0;
double   g_runningBalance = 0.0;
int      g_totalTrades    = 0;
int      g_wins           = 0;
int      g_losses         = 0;
double   g_grossProfit    = 0.0;
double   g_grossLoss      = 0.0;
int      g_curWinStreak   = 0;
int      g_curLossStreak  = 0;
int      g_maxWinStreak   = 0;
int      g_maxLossStreak  = 0;

// Histórico para curva de balance y P&L diario
struct TradeRec
{
   int      number;
   datetime closeTime;
   double   profit;
   double   balanceAfter;
};

struct DayRec
{
   datetime date;
   double   profit;
   int      count;
};

TradeRec g_tradeLog[];
DayRec   g_dayLog[];

//=====================================================================
//  VARIABLES GLOBALES — INTERFAZ GRÁFICA
//=====================================================================
// Prefijo único para todos los objetos del chart.
// Permite borrarlos todos con un único loop en GUI_Cleanup().
#define GUI_PFX        "RB_GUI_"

// Nombres de objetos de líneas de precio
#define GUI_L_RHIGH    GUI_PFX "L_RangeHigh"
#define GUI_L_RLOW     GUI_PFX "L_RangeLow"
#define GUI_L_ENTRY    GUI_PFX "L_Entry"
#define GUI_L_SL       GUI_PFX "L_SL"
#define GUI_L_TP       GUI_PFX "L_TP"

// Colores de las líneas
#define GUI_COL_RANGE  clrDodgerBlue
#define GUI_COL_ENTRY  clrGold
#define GUI_COL_SL     clrTomato
#define GUI_COL_TP     clrLimeGreen

// Nombres de labels del panel de estado
#define GUI_TXT_BG     GUI_PFX "PanelBG"
#define GUI_TXT_TITLE  GUI_PFX "Title"
#define GUI_TXT_STATUS GUI_PFX "Status"
#define GUI_TXT_PHASE  GUI_PFX "Phase"
#define GUI_TXT_RLINE  GUI_PFX "RSep"
#define GUI_TXT_RH     GUI_PFX "RangeH"
#define GUI_TXT_RL     GUI_PFX "RangeL"
#define GUI_TXT_ELINE  GUI_PFX "TSep"
#define GUI_TXT_ENT    GUI_PFX "Entry"
#define GUI_TXT_SL     GUI_PFX "SL"
#define GUI_TXT_TP     GUI_PFX "TP"
#define GUI_TXT_PROFT  GUI_PFX "Profit"

// Último estado guardado — ya no se usa para cachear, se conserva
// solo por si en futuro se necesita comparación de estado
int    g_guiLastPhase  = -1;  // reservado
string g_guiLastStatus = "";  // reservado

//+------------------------------------------------------------------+
//|  OnInit                                                          |
//+------------------------------------------------------------------+
int OnInit()
{
   // Configuración del objeto de trade
   g_trade.SetExpertMagicNumber(InpMagicNumber);
   g_trade.SetDeviationInPoints(30);
   g_trade.SetTypeFilling(ORDER_FILLING_IOC);
   g_trade.SetAsyncMode(false);

   // Crear indicadores
   if(InpEMAFilterOn)
   {
      g_emaHandle = iMA(_Symbol, PERIOD_M1, InpEMAPeriod, 0, MODE_EMA, PRICE_CLOSE);
      if(g_emaHandle == INVALID_HANDLE)
      {
         Alert("No se pudo crear la EMA. Revisa el símbolo.");
         return INIT_FAILED;
      }
   }

   if(InpATRFilterOn)
   {
      g_atrHandle = iATR(_Symbol, PERIOD_M1, InpATRPeriod);
      if(g_atrHandle == INVALID_HANDLE)
      {
         Alert("No se pudo crear el ATR. Revisa el símbolo.");
         return INIT_FAILED;
      }
   }

   // Balance inicial
   g_initBalance    = AccountInfoDouble(ACCOUNT_BALANCE);
   g_runningBalance = g_initBalance;

   // Primera entrada en curva de balance (punto 0)
   ArrayResize(g_tradeLog, 0);
   ArrayResize(g_dayLog,   0);

   Print("╔══════════════════════════════════════════╗");
   Print("║    RangeBreakout_US100  v1.30 INICIADO   ║");
   Print("╚══════════════════════════════════════════╝");
   PrintFormat("Balance inicial  : %.2f",  g_initBalance);
   PrintFormat("Modo entrada     : %s",    EnumToString(InpEntryMode));
   PrintFormat("Modo TP          : %s",    EnumToString(InpTPMode));
   PrintFormat("Trailing activo  : %s",    InpTrailingEnabled ? "SI" : "NO");
   PrintFormat("Filtro EMA       : %s",    InpEMAFilterOn     ? "SI" : "NO");
   PrintFormat("Filtro ATR       : %s",    InpATRFilterOn     ? "SI" : "NO");
   PrintFormat("Broker offset    : +%d h (NY %02d:%02d → servidor %02d:%02d)",
               InpBrokerOffsetHrs,
               InpRangeStartHour, InpRangeStartMin,
               (InpRangeStartHour + InpBrokerOffsetHrs) % 24, InpRangeStartMin);

   // Prioridad de cálculo de lote: FixedLots > RiskUSD > RiskPercent
   if(InpFixedLots > 0.0)
      PrintFormat("Modo riesgo      : LOTE FIJO (%.2f lots)", InpFixedLots);
   else if(InpRiskUSD > 0.0)
      PrintFormat("Modo riesgo      : USD FIJO ($%.2f por trade)", InpRiskUSD);
   else
      PrintFormat("Modo riesgo      : PORCENTAJE (%.2f%% del balance)", InpRiskPercent);

   // Inicializar interfaz gráfica
   if(InpShowGUI) GUI_Init();

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//|  OnDeinit                                                        |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   // Limpiar interfaz gráfica
   if(InpShowGUI) GUI_Cleanup();

   // Liberar indicadores
   if(g_emaHandle != INVALID_HANDLE) IndicatorRelease(g_emaHandle);
   if(g_atrHandle != INVALID_HANDLE) IndicatorRelease(g_atrHandle);

   // Exportar resultados al final del backtest o al quitar el EA
   if(InpExportResults)
   {
      Print("=== EXPORTANDO RESULTADOS ===");
      BuildTradeLogFromHistory(); // Reconstruir desde historia completa
      ExportMetrics();
      ExportTradeLog();
      ExportDailyPnL();
      ExportBalanceCurve();
      Print("=== EXPORTACIÓN COMPLETADA ===");
   }
}

//+------------------------------------------------------------------+
//|  OnTick — Lógica principal                                       |
//|                                                                  |
//|  Bifurcación tick vs barra según modo de entrada:                |
//|    ENTRY_WICK   → CheckWickBreak()   se ejecuta en CADA tick     |
//|    ENTRY_CLOSE  → CheckCloseBreak()  se ejecuta en NUEVA BARRA   |
//|    ENTRY_RETEST → CheckRetestBreak() se ejecuta en CADA tick     |
//|                   (máquina de estados interna)                   |
//+------------------------------------------------------------------+
void OnTick()
{
   // ── Obtener hora del servidor ─────────────────────────────────────
   datetime srvNow = TimeTradeServer();
   MqlDateTime srvDT;
   TimeToStruct(srvNow, srvDT);

   // Skip weekends
   if(srvDT.day_of_week == 0 || srvDT.day_of_week == 6) return;

   // ── Reset diario ─────────────────────────────────────────────────
   DailyReset(srvDT);

   // ── GUI: siempre antes de cualquier return ─────────────────────────
   // GUI_Update lee el estado ACTUAL del EA (ya actualizado por DailyReset
   // y ManageOpenPosition del tick anterior) y lo refleja en tiempo real.
   // Debe estar aquí, antes de todos los return tempranos, para que:
   //   • Se actualice durante construcción del rango
   //   • Se actualice durante una operación abierta (fases de trailing)
   //   • Se actualice en cualquier estado del EA
   if(InpShowGUI) GUI_Update(srvDT);

   // ── Cierre forzado — verificar en CADA tick (crítico)  ───────────
   if(IsAfterCloseTime(srvDT)) g_forceCloseActive = true;

   if(g_forceCloseActive)
   {
      if(HasOpenPosition())
      {
         bool ok = CloseAllPositions("Force Close NY");
         if(!ok)
            Print("⚠ Force Close FALLÓ — reintentando en el próximo tick...");
      }
      else
         g_forceCloseActive = false;
      return;
   }

   // ── Gestión trailing — en cada tick si hay posición abierta ──────
   if(HasOpenPosition())
   {
      ManageOpenPosition();
      return;
   }

   // ── Si ya se operó hoy, no hacer nada más ─────────────────────────
   if(g_tradedToday) return;

   // ── Detectar nueva barra M1 ───────────────────────────────────────
   datetime barTime = iTime(_Symbol, PERIOD_M1, 0);
   bool isNewBar    = (barTime != g_lastBarTime);
   if(isNewBar) g_lastBarTime = barTime;

   // ── Construir rango (solo en nueva barra — datos de velas) ────────
   if(isNewBar) UpdateRange(srvDT);

   // ── Sin rango listo: nada más que hacer ──────────────────────────
   if(!g_rangeReady) return;

   // ── Verificar filtros generales (ATR) ─────────────────────────────
   if(!PassesFilters()) return;

   // ── Despachar lógica de entrada según modo ────────────────────────
   if(InpEntryMode == ENTRY_WICK)
      CheckWickBreak();
   else if(InpEntryMode == ENTRY_CLOSE)
   {
      if(isNewBar) CheckCloseBreak();
   }
   else
      CheckRetestBreak(isNewBar);
}

//=====================================================================
//  RESET DIARIO
//  Detecta cambio de día usando la hora del servidor.
//  El "día" se identifica por la fecha del servidor, no NY, porque
//  la clave de comparación es consistente con srvDT que llega desde OnTick.
//=====================================================================
void DailyReset(MqlDateTime &dt)
{
   datetime today = StringToTime(StringFormat("%04d.%02d.%02d 00:00:00",
                                              dt.year, dt.mon, dt.day));
   if(today == g_currentDay) return;

   g_currentDay      = today;
   g_tradedToday     = false;
   g_rangeActive     = false;
   g_rangeReady      = false;
   g_rangeHigh       = 0.0;
   g_rangeLow        = DBL_MAX;
   g_breakoutLong    = false;
   g_breakoutShort   = false;
   // Reset máquina de estados RETEST
   g_retestState     = RS_IDLE;
   g_retestDirLong   = false;
   g_retestBarCount  = 0;
   // Reset máquina de fases del Trailing Stop
   g_trailPhase      = 0;
   g_trailEntry      = 0.0;
   g_trailOrigSL     = 0.0;
   g_trailIsBuy      = false;
   g_forceCloseActive = false;

   PrintFormat("--- Nuevo día (servidor): %s ---", TimeToString(today, TIME_DATE));
}

//=====================================================================
//  HELPERS DE TIEMPO — BASADOS EN HORA DEL SERVIDOR
//
//  El EA usa TimeTradeServer() como fuente de verdad.
//  Los inputs del usuario están en hora NY. Para comparar contra el
//  servidor se suma InpBrokerOffsetHrs.
//
//  ServerMinsOfDay(dt)  → minutos desde medianoche del servidor
//  NYToServerMins(h, m) → minutos del servidor equivalentes a hora NY h:m
//=====================================================================

// Convierte una hora NY (h, m) a minutos del servidor sumando el offset
int NYToServerMins(int nyHour, int nyMin)
{
   // Suma el offset y aplica módulo 24h para manejar overflow al día siguiente
   int totalMins = ((nyHour + InpBrokerOffsetHrs) % 24) * 60 + nyMin;
   return totalMins;
}

// Retorna los minutos del día actual en hora del servidor
int ServerMinsOfDay(MqlDateTime &dt)
{
   return dt.hour * 60 + dt.min;
}

//=====================================================================
//  COMPROBACIÓN CIERRE FORZADO
//  Compara minutos del servidor contra equivalente servidor de la hora de cierre NY
//=====================================================================
bool IsAfterCloseTime(MqlDateTime &dt)
{
   return ServerMinsOfDay(dt) >= NYToServerMins(InpCloseHour, InpCloseMin);
}

//=====================================================================
//  CONSTRUCCIÓN DEL RANGO
//  Ventana del rango (hora NY), convertida a hora del servidor.
//  Solo se llama en nueva barra (desde OnTick cuando isNewBar=true).
//  Usa iHigh/iLow de barra 1 (última cerrada, sin lookahead).
//=====================================================================
void UpdateRange(MqlDateTime &dt)
{
   if(g_rangeReady) return; // Rango ya finalizado para hoy

   int minNow   = ServerMinsOfDay(dt);
   int minStart = NYToServerMins(InpRangeStartHour, InpRangeStartMin);
   int minEnd   = NYToServerMins(InpRangeEndHour,   InpRangeEndMin);

   // Dentro de la ventana: acumular H/L de velas cerradas
   if(minNow >= minStart && minNow < minEnd)
   {
      g_rangeActive = true;
      double h = iHigh(_Symbol, PERIOD_M1, 1);
      double l = iLow (_Symbol, PERIOD_M1, 1);
      if(h > g_rangeHigh) g_rangeHigh = h;
      if(l < g_rangeLow)  g_rangeLow  = l;
   }

   // Ventana cerrada: fijar el rango
   if(minNow >= minEnd && g_rangeActive && !g_rangeReady)
   {
      if(g_rangeHigh > 0.0 && g_rangeLow < DBL_MAX && g_rangeHigh > g_rangeLow)
      {
         g_rangeReady = true;
         PrintFormat("RANGO LISTO | High: %.5f | Low: %.5f | Tamaño: %.0f pts",
                     g_rangeHigh, g_rangeLow,
                     (g_rangeHigh - g_rangeLow) / _Point);
      }
      else
      {
         PrintFormat("Rango inválido (High=%.5f, Low=%.5f) — sin trade hoy",
                     g_rangeHigh, g_rangeLow);
      }
   }
}

//=====================================================================
//  ── MODO 1: ENTRY_WICK — Ejecución inmediata por precio en tiempo real
//
//  Lógica:
//    BUY  → ASK supera rangeHigh en el tick actual
//    SELL → BID cae por debajo de rangeLow en el tick actual
//
//  NO usa datos de velas. Se llama en CADA tick.
//  Usa ASK para BUY (precio real de compra) y BID para SELL.
//  La guardia g_breakoutLong/Short previene doble entrada en el mismo día.
//=====================================================================
void CheckWickBreak()
{
   if(g_breakoutLong || g_breakoutShort) return; // ya operado hoy

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   if(ask > g_rangeHigh)
   {
      PrintFormat("WICK BUY | ASK %.5f > RangeHigh %.5f", ask, g_rangeHigh);
      g_breakoutLong = true;
      OpenTrade(true);
   }
   else if(bid < g_rangeLow)
   {
      PrintFormat("WICK SELL | BID %.5f < RangeLow %.5f", bid, g_rangeLow);
      g_breakoutShort = true;
      OpenTrade(false);
   }
}

//=====================================================================
//  ── MODO 2: ENTRY_CLOSE — Confirmación por cierre de vela
//
//  Lógica:
//    BUY  → Close[1] > rangeHigh (vela cerrada completamente sobre el rango)
//    SELL → Close[1] < rangeLow  (vela cerrada completamente bajo el rango)
//
//  Se llama SOLO en nueva barra (isNewBar=true desde OnTick).
//  Usa iClose(_Symbol, PERIOD_M1, 1) — datos de la barra ya cerrada.
//  Sin lookahead bias: la barra 1 es histórico confirmado.
//=====================================================================
void CheckCloseBreak()
{
   if(g_breakoutLong || g_breakoutShort) return; // ya operado hoy

   double closeP = iClose(_Symbol, PERIOD_M1, 1);

   if(closeP > g_rangeHigh)
   {
      PrintFormat("CLOSE BUY | Close[1] %.5f > RangeHigh %.5f", closeP, g_rangeHigh);
      g_breakoutLong = true;
      OpenTrade(true);
   }
   else if(closeP < g_rangeLow)
   {
      PrintFormat("CLOSE SELL | Close[1] %.5f < RangeLow %.5f", closeP, g_rangeLow);
      g_breakoutShort = true;
      OpenTrade(false);
   }
}

//=====================================================================
//  ── MODO 3: ENTRY_RETEST — Máquina de estados 3 fases
//
//  Máquina de estados (g_retestState):
//
//    RS_IDLE
//      │ (tick) ASK > rangeHigh  →  dir=LONG
//      │ (tick) BID < rangeLow   →  dir=SHORT
//      ▼
//    RS_WAIT_RETEST
//      │ (tick) precio regresa dentro del rango  ───────────────────────┐
//      │ (barra) timeout InpRetestTimeoutBars  → RS_IDLE (cancelar)    │
//      ▼                                                                │
//    RS_WAIT_SECOND_BREAK  ←──────────────────────────────────────────┘
//      │ (tick) ASK > rangeHigh (dir LONG)   → ENTRADA BUY + RS_IDLE
//      │ (tick) BID < rangeLow  (dir SHORT)  → ENTRADA SELL + RS_IDLE
//      │ (barra) timeout InpRetestTimeoutBars → RS_IDLE (cancelar)
//      │ (tick) ruptura dirección contraria  → RS_IDLE (invalidar)
//
//  Parámetro isNewBar: se usa para actualizar el contador de timeout
//  (solo se incrementa al abrir una nueva barra M1).
//=====================================================================
void CheckRetestBreak(bool isNewBar)
{
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   // Incrementar contador de timeout solo en nueva barra
   if(isNewBar && g_retestState != RS_IDLE) g_retestBarCount++;

   // Timeout global para todos los estados no-IDLE
   if(g_retestState != RS_IDLE && g_retestBarCount > InpRetestTimeoutBars)
   {
      PrintFormat("RETEST timeout (%d barras) — cancelando.", g_retestBarCount);
      ResetBreakoutState();
      return;
   }

   // ── FASE 1: IDLE → detectar 1ª ruptura (tick-based) ─────────────
   if(g_retestState == RS_IDLE)
   {
      if(ask > g_rangeHigh)
      {
         g_retestState    = RS_WAIT_RETEST;
         g_retestDirLong  = true;
         g_retestBarCount = 0;
         PrintFormat("RETEST [1/3] 1ª ruptura LONG | ASK %.5f > High %.5f — esperando retroceso",
                     ask, g_rangeHigh);
      }
      else if(bid < g_rangeLow)
      {
         g_retestState    = RS_WAIT_RETEST;
         g_retestDirLong  = false;
         g_retestBarCount = 0;
         PrintFormat("RETEST [1/3] 1ª ruptura SHORT | BID %.5f < Low %.5f — esperando retroceso",
                     bid, g_rangeLow);
      }
      return;
   }

   // ── FASE 2: WAIT_RETEST → esperar que precio regrese al rango ────
   if(g_retestState == RS_WAIT_RETEST)
   {
      bool priceInsideRange;
      if(g_retestDirLong)
         // BUY: precio regresó si el BID cae al interior del rango
         priceInsideRange = (bid <= g_rangeHigh && bid >= g_rangeLow);
      else
         // SELL: precio regresó si el ASK sube al interior del rango
         priceInsideRange = (ask >= g_rangeLow && ask <= g_rangeHigh);

      if(priceInsideRange)
      {
         g_retestState = RS_WAIT_SECOND_BREAK;
         PrintFormat("RETEST [2/3] Retroceso confirmado — esperando 2ª ruptura %s",
                     g_retestDirLong ? "alcista" : "bajista");
      }

      // Invalidar si el precio rompe en dirección contraria
      if(g_retestDirLong  && bid < g_rangeLow)  { Print("RETEST invalidado (ruptura contraria). Cancelando."); ResetBreakoutState(); }
      if(!g_retestDirLong && ask > g_rangeHigh) { Print("RETEST invalidado (ruptura contraria). Cancelando."); ResetBreakoutState(); }
      return;
   }

   // ── FASE 3: WAIT_SECOND_BREAK → esperar 2ª ruptura (entrada) ─────
   if(g_retestState == RS_WAIT_SECOND_BREAK)
   {
      if(g_retestDirLong && ask > g_rangeHigh)
      {
         PrintFormat("RETEST [3/3] 2ª ruptura LONG | ASK %.5f > High %.5f — BUY",
                     ask, g_rangeHigh);
         ResetBreakoutState();
         OpenTrade(true);
      }
      else if(!g_retestDirLong && bid < g_rangeLow)
      {
         PrintFormat("RETEST [3/3] 2ª ruptura SHORT | BID %.5f < Low %.5f — SELL",
                     bid, g_rangeLow);
         ResetBreakoutState();
         OpenTrade(false);
      }

      // Invalidar si el precio rompe en dirección contraria durante la espera
      if(g_retestDirLong  && bid < g_rangeLow)  { Print("RETEST [3/3] invalidado (ruptura contraria). Cancelando."); ResetBreakoutState(); }
      if(!g_retestDirLong && ask > g_rangeHigh) { Print("RETEST [3/3] invalidado (ruptura contraria). Cancelando."); ResetBreakoutState(); }
   }
}

//=====================================================================
//  RESET DEL ESTADO DE BREAKOUT
//  Limpia todos los flags de detección de entrada para empezar de cero.
//=====================================================================
void ResetBreakoutState()
{
   g_breakoutLong   = false;
   g_breakoutShort  = false;
   g_retestState    = RS_IDLE;
   g_retestDirLong  = false;
   g_retestBarCount = 0;
}

//=====================================================================
//  FILTROS (EMA + ATR)
//=====================================================================
bool PassesFilters()
{
   if(InpATRFilterOn)
   {
      double atrBuf[];
      ArraySetAsSeries(atrBuf, true);
      if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) < 1) return false;
      if(atrBuf[0] < InpATRMinValue)
      {
         PrintFormat("ATR filter: %.5f < %.5f — skip", atrBuf[0], InpATRMinValue);
         return false;
      }
   }
   return true; // EMA se verifica por dirección en OpenTrade()
}

bool PassesEMAFilter(bool isBuy)
{
   if(!InpEMAFilterOn) return true;

   double emaBuf[];
   ArraySetAsSeries(emaBuf, true);
   if(CopyBuffer(g_emaHandle, 0, 1, 1, emaBuf) < 1) return false;

   double closeP = iClose(_Symbol, PERIOD_M1, 1);
   if(isBuy  && closeP < emaBuf[0]) { Print("EMA filter: BUY bloqueado (precio bajo EMA)"); return false; }
   if(!isBuy && closeP > emaBuf[0]) { Print("EMA filter: SELL bloqueado (precio sobre EMA)"); return false; }
   return true;
}

//=====================================================================
//  APERTURA DE TRADE
//=====================================================================
void OpenTrade(bool isBuy)
{
   // Verificar filtro EMA por dirección
   if(!PassesEMAFilter(isBuy)) return;

   double ask   = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid   = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double point = _Point;

   double sl, tp, entryPrice;
   double slPoints;

   if(isBuy)
   {
      entryPrice = ask;
      sl         = g_rangeLow;  // SL = lado opuesto del rango
      slPoints   = (entryPrice - sl) / point;
      // Si trailing activo → sin TP fijo (el trailing gestiona la salida)
      // Si trailing inactivo → TP 1:1 según el modo configurado
      tp = (InpTrailingEnabled) ? 0.0
         : (InpTPMode == TP_RR1) ? entryPrice + (entryPrice - sl) : 0.0;
   }
   else
   {
      entryPrice = bid;
      sl         = g_rangeHigh;
      slPoints   = (sl - entryPrice) / point;
      tp = (InpTrailingEnabled) ? 0.0
         : (InpTPMode == TP_RR1) ? entryPrice - (sl - entryPrice) : 0.0;
   }

   // Validar SL mínimo
   double minSLPts = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   if(slPoints < minSLPts)
   {
      PrintFormat("SL demasiado pequeño (%.0f pts < mínimo %.0f pts). Trade cancelado.",
                  slPoints, minSLPts);
      return;
   }

   double lots = CalculateLots(slPoints);
   if(lots <= 0.0)
   {
      Print("Lotes calculados inválidos. Trade cancelado.");
      return;
   }

   bool result = false;
   if(isBuy)
      result = g_trade.Buy(lots, _Symbol, ask, sl, tp, "RB_Long");
   else
      result = g_trade.Sell(lots, _Symbol, bid, sl, tp, "RB_Short");

   if(result)
   {
      g_tradedToday = true;
      PrintFormat("TRADE ABIERTO | %s | Lots: %.2f | Entry: %.5f | SL: %.5f | TP: %s",
                  isBuy ? "BUY" : "SELL", lots, entryPrice, sl,
                  (tp > 0) ? DoubleToString(tp, _Digits) : "TRAILING");

      // Guardar datos de referencia para la máquina de fases del trailing
      if(InpTrailingEnabled)
      {
         g_trailPhase  = 0;
         g_trailEntry  = entryPrice;
         g_trailOrigSL = sl;
         g_trailIsBuy  = isBuy;
         double slDist = MathAbs(entryPrice - sl);
         double vTP    = isBuy ? entryPrice + slDist : entryPrice - slDist;
         PrintFormat("TRAIL ref | Entry: %.5f | SL dist: %.5f | TP virtual: %.5f",
                     entryPrice, slDist, vTP);
      }
   }
   else
   {
      PrintFormat("Error al abrir trade: %d — %s",
                  g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription());
   }
}

//=====================================================================
//  CÁLCULO DE LOTES — v1.31
//  Prioridad: 1) FixedLots  2) RiskUSD  3) RiskPercent
//
//  FÓRMULA CORRECTA:
//    slPriceDist = slPoints × _Point       → distancia SL en precio real
//    ticksInSL   = slPriceDist / tickSize  → nº de ticks dentro del SL
//    usdPerLot   = ticksInSL × tickVal     → USD perdidos por 1 lote si salta SL
//    lots        = riskUSD / usdPerLot
//
//  EJEMPLO US100 (_Point=0.01, tickSize=0.01, tickVal=0.01):
//    SL de 200 puntos → slPoints=20000, slPriceDist=200
//    ticksInSL = 200/0.01 = 20000
//    usdPerLot = 20000 × 0.01 = 200 USD
//    $100 riesgo → lots = 100/200 = 0.50 lotes ✓
//
//  ERROR ANTERIOR: usaba (tickVal/tickSize) directamente como
//  "valor por punto MT5", lo que aplicaba una doble-división por
//  tickSize y producía lotes ~100x más pequeños de lo correcto.
//=====================================================================
double CalculateLots(double slPoints)
{
   // ── Guardia: SL inválido ──────────────────────────────────────────
   if(slPoints <= 0.0)
   {
      Print("CalculateLots: slPoints <= 0 — trade cancelado.");
      return 0.0;
   }

   // ── Prioridad 1: Lote fijo ────────────────────────────────────────
   if(InpFixedLots > 0.0)
      return NormalizeLots(InpFixedLots);

   // ── Parámetros del símbolo ────────────────────────────────────────
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);

   if(tickVal <= 0.0 || tickSize <= 0.0)
   {
      PrintFormat("CalculateLots: tickVal=%.8f tickSize=%.8f inválidos — cancelado.",
                  tickVal, tickSize);
      return 0.0;
   }

   // ── Derivación correcta del riesgo por lote ───────────────────────
   //  1) Convertir slPoints (unidades MT5) a distancia real de precio
   double slPriceDist = slPoints * _Point;

   //  2) Contar cuántos ticks caben en esa distancia
   double ticksInSL   = slPriceDist / tickSize;

   //  3) USD que se pierden por 1 lote si el SL se activa
   double usdPerLot   = ticksInSL * tickVal;

   if(usdPerLot <= 0.0)
   {
      PrintFormat("CalculateLots: usdPerLot=%.8f inválido (slPts=%.1f, dist=%.5f) — cancelado.",
                  usdPerLot, slPoints, slPriceDist);
      return 0.0;
   }

   // ── Determinar el riesgo objetivo en USD ─────────────────────────
   double riskUSD = 0.0;

   if(InpRiskUSD > 0.0)
   {
      // Prioridad 2: USD fijo
      riskUSD = InpRiskUSD;
   }
   else if(InpRiskPercent > 0.0)
   {
      // Prioridad 3: porcentaje del balance
      riskUSD = AccountInfoDouble(ACCOUNT_BALANCE) * InpRiskPercent / 100.0;
   }
   else
   {
      Print("CalculateLots: todos los modos de riesgo están en 0 — trade cancelado.");
      return 0.0;
   }

   double lots = riskUSD / usdPerLot;

   PrintFormat("CalculateLots | SL=%.5f pts / $%.4f per lot → $%.2f riesgo = %.4f lots (pre-norm)",
               slPriceDist, usdPerLot, riskUSD, lots);

   return NormalizeLots(lots);
}

double NormalizeLots(double lots)
{
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(stepLot <= 0) return 0.0;
   lots = MathFloor(lots / stepLot) * stepLot;
   lots = MathMax(lots, minLot);
   lots = MathMin(lots, maxLot);
   return lots;
}

//=====================================================================
//  GESTIÓN DEL TRADE ABIERTO — TRAILING STOP POR FASES
//
//  Solo actúa si InpTrailingEnabled = true.
//  Se llama en cada tick mientras hay posición abierta.
//
//  Referencia: slDist = |Entry − SL_orig|  (= distancia al TP virtual)
//              pricePercent = (profit / slDist) × 100
//
//  ┌─────────────────────────────────────────────────────────────────┐
//  │  FASE 0 — HOLD                                                  │
//  │  pricePercent < InpTrailBEPct (def: 50%)                        │
//  │  SL sin mover. Riesgo máximo activo.                            │
//  ├─────────────────────────────────────────────────────────────────┤
//  │  FASE 1 — BREAKEVEN          [trigger: ≥ InpTrailBEPct %]      │
//  │  SL → entrada (0% de pérdida posible)                           │
//  ├─────────────────────────────────────────────────────────────────┤
//  │  FASE 2 → 3 — LOCK           [trigger: ≥ InpTrailLockPct %]    │
//  │  SL → entrada + InpTrailLockAtPct % de slDist                   │
//  │  Transición automática a Fase 3.                                │
//  ├─────────────────────────────────────────────────────────────────┤
//  │  FASE 3 — TRAILING POR PORCENTAJE                               │
//  │                                                                 │
//  │  Escalonado cada InpTrailStepPct % a partir de InpTrailLockPct  │
//  │                                                                 │
//  │  Ej: LockPct=100%, StepPct=30%                                  │
//  │    Precio 130% → SL al 100%  (LockPct + 0 pasos)               │
//  │    Precio 160% → SL al 130%  (LockPct + 1 paso)                │
//  │    Precio 190% → SL al 160%  (LockPct + 2 pasos)               │
//  │    ...                                                          │
//  │  Fórmula:                                                       │
//  │    n = floor((pricePct − LockPct) / StepPct)                    │
//  │    slTargetPct = LockPct + (n − 1) × StepPct                   │
//  │    slTargetPct = max(slTargetPct, LockAtPct)  ← nunca retrocede │
//  └─────────────────────────────────────────────────────────────────┘
//=====================================================================
void ManageOpenPosition()
{
   // Solo si trailing está activado en los inputs
   if(!InpTrailingEnabled) return;
   // Seleccionar la posición del EA
   if(!g_pos.SelectByMagic(_Symbol, InpMagicNumber)) return;

   ulong  ticket    = g_pos.Ticket();
   double currentSL = g_pos.StopLoss();
   double bid       = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask       = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double point     = _Point;

   // Precio actual según dirección (precio al que se cerraría ahora)
   double nowPrice  = g_trailIsBuy ? bid : ask;

   // Distancia SL original (= tamaño del TP virtual)
   double slDist    = MathAbs(g_trailEntry - g_trailOrigSL);
   if(slDist <= 0.0) return;

   // TP virtual (referencia 1:1 — no está en el broker)
   double virtualTP = g_trailIsBuy ? g_trailEntry + slDist
                                   : g_trailEntry - slDist;

   // Profit actual en distancia de precio (positivo = en ganancia)
   double profit    = g_trailIsBuy ? (nowPrice - g_trailEntry)
                                   : (g_trailEntry - nowPrice);

   // Porcentaje del recorrido Entry→TP virtual que lleva el precio ahora
   double pricePct  = (slDist > 0.0) ? (profit / slDist) * 100.0 : 0.0;

   // ──────────────────────────────────────────────────────────────────
   //  FASE 0 — SL DINÁMICO PRE-BREAKEVEN
   //
   //  Mueve el SL progresivamente desde el SL original hacia BE
   //  antes de que se active el trigger fijo de breakeven.
   //  Cede el control en cuanto g_trailPhase pasa a 1.
   //
   //  dynSLpct = cuánto (%) del camino SL_orig→Entry ha subido el SL
   //  newSL    = SL_orig + dynSLpct% × slDist  (hacia Entry)
   // ──────────────────────────────────────────────────────────────────
   if(g_trailPhase == 0 && InpDynSLMode != DYN_SL_OFF && pricePct > 0.0)
   {
      double dynSLpct = 0.0;

      if(InpDynSLMode == DYN_SL_PROPORTIONAL)
      {
         // Por cada 1% que avanza el precio, el SL sube InpDynSLRatio%
         // hacia BE desde su posición original.
         // Cap en InpTrailBEPct-1 para no solaparse con el trigger de BE.
         dynSLpct = MathMin(pricePct * InpDynSLRatio,
                            InpTrailBEPct - 1.0);
      }
      else if(InpDynSLMode == DYN_SL_TRIGGER)
      {
         // Salto único: si el precio llegó al trigger, SL salta a MovePct
         if(pricePct >= InpDynSLTrigPct)
            dynSLpct = InpDynSLMovePct;
      }

      if(dynSLpct > 0.0)
      {
         // Calcular el precio real del nuevo SL
         // BUY:  SL sube desde SL_orig añadiendo dynSLpct% de slDist
         // SELL: SL baja desde SL_orig restando dynSLpct% de slDist
         double newDynSL = g_trailIsBuy
            ? NormalizeDouble(g_trailOrigSL + slDist * dynSLpct / 100.0, _Digits)
            : NormalizeDouble(g_trailOrigSL - slDist * dynSLpct / 100.0, _Digits);

         // Solo mover si mejora el SL actual (nunca retroceder)
         // y supera el guard de puntos mínimos (anti-spam al broker)
         bool betterDyn = g_trailIsBuy
            ? (newDynSL > currentSL + InpTrailingStepPts * point)
            : (currentSL == 0.0 || newDynSL < currentSL - InpTrailingStepPts * point);

         if(betterDyn)
         {
            if(g_trade.PositionModify(ticket, newDynSL, 0.0))
               PrintFormat("TRAIL [F0-DynSL] SL → %.5f (%.1f%% hacia BE) | precio %.1f%%",
                           newDynSL, dynSLpct, pricePct);
         }
      }
   }

   // ──────────────────────────────────────────────────────────────────
   //  FASE 0 → 1: precio alcanzó InpTrailBEPct% del TP virtual
   // ──────────────────────────────────────────────────────────────────
   if(g_trailPhase == 0 && profit >= slDist * (InpTrailBEPct / 100.0))
   {
      double beSL = NormalizeDouble(g_trailEntry, _Digits);
      bool better = g_trailIsBuy ? (beSL > currentSL + point)
                                 : (currentSL == 0.0 || beSL < currentSL - point);
      if(better && g_trade.PositionModify(ticket, beSL, 0.0))
      {
         g_trailPhase = 1;
         PrintFormat("TRAIL [F1] BREAKEVEN | SL → %.5f | trigger %.0f%% alcanzado",
                     beSL, InpTrailBEPct);
      }
      return;
   }

   // ──────────────────────────────────────────────────────────────────
   //  FASE 1 → 3: precio alcanzó InpTrailLockPct% → lock + trailing
   // ──────────────────────────────────────────────────────────────────
   if(g_trailPhase == 1 && profit >= slDist * (InpTrailLockPct / 100.0))
   {
      double lockSL = g_trailIsBuy
                      ? NormalizeDouble(g_trailEntry + slDist * (InpTrailLockAtPct / 100.0), _Digits)
                      : NormalizeDouble(g_trailEntry - slDist * (InpTrailLockAtPct / 100.0), _Digits);
      bool better = g_trailIsBuy ? (lockSL > currentSL + point)
                                 : (currentSL == 0.0 || lockSL < currentSL - point);
      if(better && g_trade.PositionModify(ticket, lockSL, 0.0))
      {
         PrintFormat("TRAIL [F2] LOCK %.0f%% | SL → %.5f | trigger %.0f%%",
                     InpTrailLockAtPct, lockSL, InpTrailLockPct);
      }
      g_trailPhase = 3; // Pasar a trailing aunque el modify fallara (reintentará)
      return;
   }

   // ──────────────────────────────────────────────────────────────────
   //  FASE 3 — TRAILING POR PORCENTAJE (escalonado)
   //
   //  El SL sube en escalones de InpTrailStepPct cada vez que el
   //  precio avanza otro paso. Nunca retrocede.
   // ──────────────────────────────────────────────────────────────────
   if(g_trailPhase == 3)
   {
      // pricePct ya calculado arriba (profit / slDist × 100)

      // Cuántos pasos completos ha avanzado el precio desde el lock trigger
      double stepsAboveLock = MathFloor((pricePct - InpTrailLockPct) / InpTrailStepPct);

      // SL objetivo: LockPct + (pasos − 1) × StepPct
      // Con 1 paso: SL en LockPct (TP virtual)
      // Con 2 pasos: SL en LockPct + StepPct, etc.
      double slTargetPct = InpTrailLockPct + (stepsAboveLock - 1.0) * InpTrailStepPct;

      // Floor: nunca bajar del nivel del lock
      slTargetPct = MathMax(slTargetPct, InpTrailLockAtPct);

      // Convertir porcentaje a precio real
      double newSL = g_trailIsBuy
                     ? NormalizeDouble(g_trailEntry + slDist * slTargetPct / 100.0, _Digits)
                     : NormalizeDouble(g_trailEntry - slDist * slTargetPct / 100.0, _Digits);

      // Solo modificar si el SL mejoraría al menos InpTrailingStepPts puntos
      bool better = g_trailIsBuy
                    ? (newSL > currentSL + InpTrailingStepPts * point)
                    : (currentSL == 0.0 || newSL < currentSL - InpTrailingStepPts * point);

      if(better)
      {
         if(g_trade.PositionModify(ticket, newSL, 0.0))
            PrintFormat("TRAIL [F3] SL → %.5f (%.1f%% del recorrido) | precio en %.1f%%",
                        newSL, slTargetPct, pricePct);
      }
   }
}

//=====================================================================
//  POSICIONES
//=====================================================================
bool HasOpenPosition()
{
   for(int i = 0; i < PositionsTotal(); i++)
   {
      if(g_pos.SelectByIndex(i))
      {
         if(g_pos.Symbol() == _Symbol && g_pos.Magic() == InpMagicNumber)
            return true;
      }
   }
   return false;
}

// Cierra todas las posiciones del EA. Devuelve true si al terminar
// no queda ninguna posición abierta (cierre confirmado).
bool CloseAllPositions(string comment = "")
{
   bool allClosed = true;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(g_pos.SelectByIndex(i))
      {
         if(g_pos.Symbol() == _Symbol && g_pos.Magic() == InpMagicNumber)
         {
            if(!g_trade.PositionClose(g_pos.Ticket()))
            {
               PrintFormat("Error cerrando posición %llu (retcode %d): %s",
                           g_pos.Ticket(),
                           g_trade.ResultRetcode(),
                           g_trade.ResultRetcodeDescription());
               allClosed = false;
            }
            else if(comment != "")
               PrintFormat("%s — ticket %llu cerrado.", comment, g_pos.Ticket());
         }
      }
   }
   return allClosed;
}

//=====================================================================
//  RECONSTRUCCIÓN DEL HISTORIAL DESDE MT5 HISTORY
//  (Método robusto para backtest — se llama en OnDeinit)
//=====================================================================
void BuildTradeLogFromHistory()
{
   // Reset acumuladores
   g_totalTrades    = 0;
   g_wins           = 0;
   g_losses         = 0;
   g_grossProfit    = 0.0;
   g_grossLoss      = 0.0;
   g_maxWinStreak   = 0;
   g_maxLossStreak  = 0;
   g_curWinStreak   = 0;
   g_curLossStreak  = 0;
   g_runningBalance = g_initBalance;

   ArrayResize(g_tradeLog, 0);
   ArrayResize(g_dayLog,   0);

   HistorySelect(0, TimeCurrent());

   int dealsTotal = HistoryDealsTotal();
   for(int i = 0; i < dealsTotal; i++)
   {
      ulong ticket = HistoryDealGetTicket(i);
      if(ticket == 0) continue;

      // Solo deals de nuestro EA
      if(HistoryDealGetInteger(ticket, DEAL_MAGIC) != InpMagicNumber) continue;
      // Solo deals de salida (OUT) — estos tienen el P&L real
      if(HistoryDealGetInteger(ticket, DEAL_ENTRY) != DEAL_ENTRY_OUT) continue;

      double profit  = HistoryDealGetDouble(ticket, DEAL_PROFIT)
                     + HistoryDealGetDouble(ticket, DEAL_COMMISSION)
                     + HistoryDealGetDouble(ticket, DEAL_SWAP);
      datetime tClose = (datetime)HistoryDealGetInteger(ticket, DEAL_TIME);

      g_totalTrades++;
      g_runningBalance += profit;

      // Clasificar
      if(profit > 0)
      {
         g_wins++;
         g_grossProfit += profit;
         g_curWinStreak++;
         g_curLossStreak = 0;
         if(g_curWinStreak > g_maxWinStreak) g_maxWinStreak = g_curWinStreak;
      }
      else if(profit < 0)
      {
         g_losses++;
         g_grossLoss += MathAbs(profit);
         g_curLossStreak++;
         g_curWinStreak = 0;
         if(g_curLossStreak > g_maxLossStreak) g_maxLossStreak = g_curLossStreak;
      }

      // Guardar registro
      int n = ArraySize(g_tradeLog);
      ArrayResize(g_tradeLog, n + 1);
      g_tradeLog[n].number      = g_totalTrades;
      g_tradeLog[n].closeTime   = tClose;
      g_tradeLog[n].profit      = profit;
      g_tradeLog[n].balanceAfter= g_runningBalance;

      // P&L diario
      MqlDateTime dt;
      TimeToStruct(tClose, dt);
      datetime dayKey = StringToTime(StringFormat("%04d.%02d.%02d 00:00:00",
                                                  dt.year, dt.mon, dt.day));
      AddToDayLog(dayKey, profit);
   }

   PrintFormat("Trades procesados: %d | Wins: %d | Losses: %d",
               g_totalTrades, g_wins, g_losses);
}

void AddToDayLog(datetime date, double profit)
{
   for(int i = 0; i < ArraySize(g_dayLog); i++)
   {
      if(g_dayLog[i].date == date)
      {
         g_dayLog[i].profit += profit;
         g_dayLog[i].count++;
         return;
      }
   }
   int n = ArraySize(g_dayLog);
   ArrayResize(g_dayLog, n + 1);
   g_dayLog[n].date   = date;
   g_dayLog[n].profit = profit;
   g_dayLog[n].count  = 1;
}

//=====================================================================
//  EXPORTACIÓN — MÉTRICAS PRINCIPALES
//=====================================================================
void ExportMetrics()
{
   // Intentar obtener estadísticas del Tester (más precisas)
   double netProfit      = g_grossProfit - g_grossLoss;
   double profitFactor   = (g_grossLoss > 0) ? g_grossProfit / g_grossLoss : 0.0;
   double winRate        = (g_totalTrades > 0) ? (double)g_wins / g_totalTrades * 100.0 : 0.0;
   double expectedPayoff = (g_totalTrades > 0) ? netProfit / g_totalTrades : 0.0;
   double avgWin         = (g_wins    > 0) ? g_grossProfit / g_wins    : 0.0;
   double avgLoss        = (g_losses  > 0) ? g_grossLoss   / g_losses  : 0.0;

   double ddBalance  = 0.0;
   double ddEquity   = 0.0;
   double sharpe     = 0.0;
   double recovery   = 0.0;

   // Usar estadísticas oficiales del Strategy Tester si están disponibles
   if(MQLInfoInteger(MQL_TESTER))
   {
      netProfit      = TesterStatistics(STAT_PROFIT);
      profitFactor   = TesterStatistics(STAT_PROFIT_FACTOR);
      expectedPayoff = TesterStatistics(STAT_EXPECTED_PAYOFF);
      sharpe         = TesterStatistics(STAT_SHARPE_RATIO);
      recovery       = TesterStatistics(STAT_RECOVERY_FACTOR);
      ddBalance      = TesterStatistics(STAT_BALANCE_DD);
      ddEquity       = TesterStatistics(STAT_EQUITY_DD);
   }

   // Escribir archivo CSV
   string fname = InpFilePrefix + "_Metrics.csv";
   int fh = FileOpen(fname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ",");
   if(fh == INVALID_HANDLE) { Print("Error al abrir ", fname); return; }

   // EXACTAMENTE los labels solicitados
   FileWrite(fh, "Metric", "Value");
   FileWrite(fh, "Total Net Profit",       DoubleToString(netProfit,      2));
   FileWrite(fh, "Gross Profit",           DoubleToString(g_grossProfit,  2));
   FileWrite(fh, "Gross Loss",             DoubleToString(g_grossLoss,    2));
   FileWrite(fh, "Profit Factor",          DoubleToString(profitFactor,   2));
   FileWrite(fh, "Expected Payoff",        DoubleToString(expectedPayoff, 2));
   FileWrite(fh, "Recovery Factor",        DoubleToString(recovery,       2));
   FileWrite(fh, "Sharpe Ratio",           DoubleToString(sharpe,         2));
   FileWrite(fh, "Drawdown (Balance)",     DoubleToString(ddBalance,      2));
   FileWrite(fh, "Drawdown (Equity)",      DoubleToString(ddEquity,       2));
   FileWrite(fh, "Total Trades",           IntegerToString(g_totalTrades));
   FileWrite(fh, "Win Rate (%)",           DoubleToString(winRate,        2));
   FileWrite(fh, "Average Profit Trade",   DoubleToString(avgWin,         2));
   FileWrite(fh, "Average Loss Trade",     DoubleToString(avgLoss,        2));
   FileWrite(fh, "Max Consecutive Wins",   IntegerToString(g_maxWinStreak));
   FileWrite(fh, "Max Consecutive Losses", IntegerToString(g_maxLossStreak));

   FileClose(fh);
   Print("Métricas exportadas: ", fname);
}

//=====================================================================
//  EXPORTACIÓN — HISTORIAL DE TRADES (para equity curve)
//=====================================================================
void ExportTradeLog()
{
   string fname = InpFilePrefix + "_Trades.csv";
   int fh = FileOpen(fname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ",");
   if(fh == INVALID_HANDLE) { Print("Error al abrir ", fname); return; }

   FileWrite(fh, "Trade#", "DateTime", "Profit", "Balance");

   for(int i = 0; i < ArraySize(g_tradeLog); i++)
   {
      FileWrite(fh,
                IntegerToString(g_tradeLog[i].number),
                TimeToString(g_tradeLog[i].closeTime, TIME_DATE | TIME_MINUTES),
                DoubleToString(g_tradeLog[i].profit,      2),
                DoubleToString(g_tradeLog[i].balanceAfter, 2));
   }

   FileClose(fh);
   Print("Trade log exportado: ", fname);
}

//=====================================================================
//  EXPORTACIÓN — P&L DIARIO
//=====================================================================
void ExportDailyPnL()
{
   string fname = InpFilePrefix + "_DailyPnL.csv";
   int fh = FileOpen(fname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ",");
   if(fh == INVALID_HANDLE) { Print("Error al abrir ", fname); return; }

   FileWrite(fh, "Date", "Daily Profit", "Trades");

   for(int i = 0; i < ArraySize(g_dayLog); i++)
   {
      FileWrite(fh,
                TimeToString(g_dayLog[i].date, TIME_DATE),
                DoubleToString(g_dayLog[i].profit, 2),
                IntegerToString(g_dayLog[i].count));
   }

   FileClose(fh);
   Print("Daily P&L exportado: ", fname);
}

//=====================================================================
//  EXPORTACIÓN — CURVA DE BALANCE
//=====================================================================
void ExportBalanceCurve()
{
   string fname = InpFilePrefix + "_BalanceCurve.csv";
   int fh = FileOpen(fname, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ",");
   if(fh == INVALID_HANDLE) { Print("Error al abrir ", fname); return; }

   FileWrite(fh, "Trade#", "DateTime", "Balance");

   // Punto inicial
   FileWrite(fh, "0", "Start", DoubleToString(g_initBalance, 2));

   for(int i = 0; i < ArraySize(g_tradeLog); i++)
   {
      FileWrite(fh,
                IntegerToString(g_tradeLog[i].number),
                TimeToString(g_tradeLog[i].closeTime, TIME_DATE | TIME_MINUTES),
                DoubleToString(g_tradeLog[i].balanceAfter, 2));
   }

   FileClose(fh);
   Print("Curva de balance exportada: ", fname);
}

//=====================================================================
//  INTERFAZ GRÁFICA — IMPLEMENTACIÓN COMPLETA
//=====================================================================

//---------------------------------------------------------------------
//  GUI_CreateLine — crea o actualiza una línea horizontal de precio
//---------------------------------------------------------------------
void GUI_CreateLine(string name, double price, color clr,
                    ENUM_LINE_STYLE style, int width, string tooltip)
{
   if(price <= 0.0)
   {
      // Precio no disponible → ocultar línea si existe
      if(ObjectFind(0, name) >= 0) ObjectDelete(0, name);
      return;
   }

   if(ObjectFind(0, name) < 0)
      ObjectCreate(0, name, OBJ_HLINE, 0, 0, price);

   ObjectSetDouble(0, name, OBJPROP_PRICE,   price);
   ObjectSetInteger(0, name, OBJPROP_COLOR,   clr);
   ObjectSetInteger(0, name, OBJPROP_STYLE,   style);
   ObjectSetInteger(0, name, OBJPROP_WIDTH,   width);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_BACK,    true);
   ObjectSetString(0, name, OBJPROP_TOOLTIP,  tooltip);
}

//---------------------------------------------------------------------
//  GUI_CreateLabel — crea o actualiza un label de texto en el chart
//---------------------------------------------------------------------
void GUI_CreateLabel(string name, int x, int y,
                     string text, color clr, int fontSize = 9,
                     string font = "Consolas")
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER,  CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_BACK,    false);
   }
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetString(0, name, OBJPROP_TEXT,      text);
   ObjectSetInteger(0, name, OBJPROP_COLOR,    clr);
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE,  fontSize);
   ObjectSetString(0, name, OBJPROP_FONT,       font);
}

//---------------------------------------------------------------------
//  GUI_CreateRect — crea o actualiza un rectángulo de fondo (panel)
//---------------------------------------------------------------------
void GUI_CreateRect(string name, int x, int y, int w, int h,
                    color bg, color border)
{
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER,  CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_BACK,    false);
   }
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_XSIZE,     w);
   ObjectSetInteger(0, name, OBJPROP_YSIZE,     h);
   ObjectSetInteger(0, name, OBJPROP_BGCOLOR,   bg);
   ObjectSetInteger(0, name, OBJPROP_COLOR,     border);
   ObjectSetInteger(0, name, OBJPROP_BORDER_TYPE, BORDER_FLAT);
   ObjectSetInteger(0, name, OBJPROP_WIDTH,     1);
}

//---------------------------------------------------------------------
//  GUI_PhaseLabel — texto descriptivo de la fase de trailing
//---------------------------------------------------------------------
string GUI_PhaseLabel(int phase, bool trailingEnabled)
{
   if(!trailingEnabled) return "TP FIJO  (Trailing OFF)";
   switch(phase)
   {
      case 0: return "Fase 0 — HOLD  (SL en original)";
      case 1: return "Fase 1 — BREAKEVEN  (SL en entrada)";
      case 2: return "Fase 2 — LOCK  (SL asegurado)";
      case 3: return "Fase 3 — TRAILING %  (SL escalonado)";
   }
   return "—";
}

//---------------------------------------------------------------------
//  GUI_PhaseColor — color según fase
//---------------------------------------------------------------------
color GUI_PhaseColor(int phase)
{
   switch(phase)
   {
      case 0: return clrSilver;
      case 1: return clrDodgerBlue;
      case 2: return clrGold;
      case 3: return clrLimeGreen;
   }
   return clrWhite;
}

//---------------------------------------------------------------------
//  GUI_StatusText — texto de estado general del EA
//---------------------------------------------------------------------
string GUI_StatusText(bool rangeReady, bool rangeActive,
                      bool tradedToday, bool hasPos,
                      bool forceClose, bool isBuy)
{
   if(forceClose)           return "⛔  SESIÓN CERRADA  (Force Close)";
   if(hasPos)
      return isBuy ? "▲  EN OPERACIÓN — BUY"
                   : "▼  EN OPERACIÓN — SELL";
   if(tradedToday)          return "✔  OPERACIÓN CERRADA HOY";
   if(rangeReady)           return "◎  RANGO LISTO — Buscando señal";
   if(rangeActive)          return "⟳  CONSTRUYENDO RANGO...";
   return                          "◷  ESPERANDO VENTANA DE RANGO";
}

//---------------------------------------------------------------------
//  GUI_StatusColor — color del status según estado
//---------------------------------------------------------------------
color GUI_StatusColor(bool hasPos, bool tradedToday,
                      bool forceClose, bool isBuy)
{
   if(forceClose)   return clrTomato;
   if(hasPos)       return isBuy ? clrLimeGreen : clrTomato;
   if(tradedToday)  return clrGold;
   return                  clrSilver;
}

//---------------------------------------------------------------------
//  GUI_Init — crear todos los objetos iniciales del panel
//---------------------------------------------------------------------
void GUI_Init()
{
   int px = InpGUIPanelX;
   int py = InpGUIPanelY;
   int pw = 310;    // ancho del panel en píxeles
   int ph = 230;    // alto del panel en píxeles
   int lh = 18;     // line height

   // Fondo del panel
   GUI_CreateRect(GUI_TXT_BG, px, py, pw, ph,
                  C'18,22,30', C'50,60,80');

   // Título
   GUI_CreateLabel(GUI_TXT_TITLE, px+10, py+8,
                   "  RANGE BREAKOUT — US100", clrWhite, 10);

   // Separador visual (línea de guiones)
   GUI_CreateLabel(GUI_TXT_RLINE, px+10, py+26,
                   "──────────────────────────────", C'70,80,100', 8);

   // STATUS
   GUI_CreateLabel(GUI_TXT_STATUS, px+10, py+38,
                   "◷  ESPERANDO VENTANA DE RANGO", clrSilver, 9);

   // FASE DE TRAILING
   GUI_CreateLabel(GUI_TXT_PHASE, px+10, py+58,
                   "Fase: —", clrSilver, 9);

   // Separador 2
   GUI_CreateLabel(GUI_TXT_ELINE, px+10, py+76,
                   "──────────────────────────────", C'70,80,100', 8);

   // Niveles de precio
   GUI_CreateLabel(GUI_TXT_RH,  px+10, py+88,
                   "Rango High :  —", GUI_COL_RANGE, 9);
   GUI_CreateLabel(GUI_TXT_RL,  px+10, py+106,
                   "Rango Low  :  —", GUI_COL_RANGE, 9);
   GUI_CreateLabel(GUI_TXT_ENT, px+10, py+124,
                   "Entry      :  —", GUI_COL_ENTRY, 9);
   GUI_CreateLabel(GUI_TXT_SL,  px+10, py+142,
                   "Stop Loss  :  —", GUI_COL_SL,    9);
   GUI_CreateLabel(GUI_TXT_TP,  px+10, py+160,
                   "TP Virtual :  —", GUI_COL_TP,    9);

   // Separador 3
   GUI_CreateLabel(GUI_TXT_RLINE+"2", px+10, py+178,
                   "──────────────────────────────", C'70,80,100', 8);

   // P&L flotante
   GUI_CreateLabel(GUI_TXT_PROFT, px+10, py+190,
                   "P&L flotante :  —", clrSilver, 9);

   ChartRedraw(0);
}

//---------------------------------------------------------------------
//  GUI_Update — refrescar todos los valores en cada tick
//---------------------------------------------------------------------
void GUI_Update(MqlDateTime &srvDT)
{
   int px = InpGUIPanelX;
   int py = InpGUIPanelY;
   int lh = 18;

   // ── Obtener estado actual ─────────────────────────────────────────
   bool hasPos   = HasOpenPosition();
   bool isBuy    = g_trailIsBuy;

   // Leer SL y TP de la posición abierta si existe
   double liveSL   = 0.0;
   double liveProf = 0.0;

   if(hasPos && g_pos.SelectByMagic(_Symbol, InpMagicNumber))
   {
      liveSL   = g_pos.StopLoss();
      liveProf = g_pos.Profit() + g_pos.Swap() + g_pos.Commission();
   }

   // TP virtual: entrada ± slDist
   double slDist   = (g_trailEntry > 0.0 && g_trailOrigSL > 0.0)
                     ? MathAbs(g_trailEntry - g_trailOrigSL) : 0.0;
   double virtualTP = 0.0;
   if(g_trailEntry > 0.0 && slDist > 0.0)
      virtualTP = isBuy ? g_trailEntry + slDist
                        : g_trailEntry - slDist;

   // ── ESTADO GENERAL ────────────────────────────────────────────────
   string statusTxt = GUI_StatusText(g_rangeReady, g_rangeActive,
                                     g_tradedToday, hasPos,
                                     g_forceCloseActive, isBuy);
   color  statusCol = GUI_StatusColor(hasPos, g_tradedToday,
                                      g_forceCloseActive, isBuy);
   // Siempre redibuja — el estado cambia en cualquier tick
   GUI_CreateLabel(GUI_TXT_STATUS, px+10, py+38,
                   statusTxt, statusCol, 9);

   // ── FASE DE TRAILING ──────────────────────────────────────────────
   // Siempre redibuja — la fase puede cambiar en cualquier tick de operación
   {
      string phaseTxt = "Fase: " + GUI_PhaseLabel(g_trailPhase, InpTrailingEnabled);
      color  phaseCol = GUI_PhaseColor(g_trailPhase);
      GUI_CreateLabel(GUI_TXT_PHASE, px+10, py+58, phaseTxt, phaseCol, 9);
   }

   // ── NIVELES DE PRECIO — LABELS ────────────────────────────────────
   // El rango se muestra tanto durante construcción (g_rangeActive)
   // como cuando está listo (g_rangeReady), para que el usuario vea
   // el H/L actualizarse en tiempo real mientras se forma el rango.
   bool hasRangeHigh = (g_rangeHigh > 0.0);
   double rlVal      = (g_rangeLow < DBL_MAX) ? g_rangeLow : 0.0;
   bool hasRangeLow  = (rlVal > 0.0);

   // Range High — muestra si hay dato (activo o listo)
   string rhTxt = hasRangeHigh
                  ? StringFormat("Rango High :  %.5f  %s",
                                 g_rangeHigh,
                                 g_rangeReady ? "" : "(en construcción)")
                  : "Rango High :  —";
   color rhCol = g_rangeReady ? GUI_COL_RANGE : clrSteelBlue;
   GUI_CreateLabel(GUI_TXT_RH, px+10, py+88, rhTxt, rhCol, 9);

   // Range Low — muestra si hay dato
   string rlTxt = hasRangeLow
                  ? StringFormat("Rango Low  :  %.5f  %s",
                                 rlVal,
                                 g_rangeReady ? "" : "(en construcción)")
                  : "Rango Low  :  —";
   GUI_CreateLabel(GUI_TXT_RL, px+10, py+106, rlTxt, rhCol, 9);

   // Entry
   string entTxt = (g_trailEntry > 0.0)
                   ? StringFormat("Entry      :  %.5f", g_trailEntry)
                   : "Entry      :  —";
   GUI_CreateLabel(GUI_TXT_ENT, px+10, py+124, entTxt, GUI_COL_ENTRY, 9);

   // Stop Loss (vivo si hay posición, original si no)
   double slToShow = hasPos ? liveSL : g_trailOrigSL;
   string slTxt = (slToShow > 0.0)
                  ? StringFormat("Stop Loss  :  %.5f", slToShow)
                  : "Stop Loss  :  —";
   GUI_CreateLabel(GUI_TXT_SL, px+10, py+142, slTxt, GUI_COL_SL, 9);

   // TP Virtual
   string tpTxt = (virtualTP > 0.0)
                  ? StringFormat("TP Virtual :  %.5f", virtualTP)
                  : "TP Virtual :  —";
   GUI_CreateLabel(GUI_TXT_TP, px+10, py+160, tpTxt, GUI_COL_TP, 9);

   // P&L flotante
   string profTxt;
   color  profCol;
   if(hasPos)
   {
      profTxt = StringFormat("P&L flotante :  %+.2f USD", liveProf);
      profCol = (liveProf >= 0.0) ? clrLimeGreen : clrTomato;
   }
   else
   {
      profTxt = "P&L flotante :  —";
      profCol = clrSilver;
   }
   GUI_CreateLabel(GUI_TXT_PROFT, px+10, py+190, profTxt, profCol, 9);

   // ── LÍNEAS DE PRECIO EN EL CHART ─────────────────────────────────
   // Range High — visible durante construcción Y cuando está listo
   GUI_CreateLine(GUI_L_RHIGH,
                  hasRangeHigh ? g_rangeHigh : 0.0,
                  g_rangeReady ? GUI_COL_RANGE : clrSteelBlue,
                  g_rangeReady ? STYLE_DASH : STYLE_DOT, 1,
                  StringFormat("Rango High: %.5f%s",
                               g_rangeHigh,
                               g_rangeReady ? "" : " (construyendo)"));

   // Range Low — visible durante construcción Y cuando está listo
   GUI_CreateLine(GUI_L_RLOW,
                  hasRangeLow ? rlVal : 0.0,
                  g_rangeReady ? GUI_COL_RANGE : clrSteelBlue,
                  g_rangeReady ? STYLE_DASH : STYLE_DOT, 1,
                  StringFormat("Rango Low: %.5f%s",
                               rlVal,
                               g_rangeReady ? "" : " (construyendo)"));

   // Entrada
   GUI_CreateLine(GUI_L_ENTRY,
                  g_trailEntry,
                  GUI_COL_ENTRY, STYLE_SOLID, 2,
                  StringFormat("Entry: %.5f", g_trailEntry));

   // Stop Loss vivo
   GUI_CreateLine(GUI_L_SL,
                  slToShow,
                  GUI_COL_SL, STYLE_SOLID, 2,
                  StringFormat("Stop Loss: %.5f", slToShow));

   // TP Virtual
   GUI_CreateLine(GUI_L_TP,
                  virtualTP,
                  GUI_COL_TP, STYLE_DASHDOTDOT, 2,
                  StringFormat("TP Virtual: %.5f", virtualTP));

   ChartRedraw(0);
}

//---------------------------------------------------------------------
//  GUI_Cleanup — eliminar todos los objetos del chart al desmontar
//---------------------------------------------------------------------
void GUI_Cleanup()
{
   // Eliminar todos los objetos con el prefijo del EA
   int total = ObjectsTotal(0, -1, -1);
   for(int i = total - 1; i >= 0; i--)
   {
      string name = ObjectName(0, i, -1, -1);
      if(StringFind(name, GUI_PFX) == 0)
         ObjectDelete(0, name);
   }
   ChartRedraw(0);
}
