import { createDashboardPage } from "./DashboardPage.js";
import { createClientsPage } from "./ClientsPage.js";
import { createCalendarPage } from "./CalendarPage.js";
import { createCommercialCalendarPage } from "./CommercialCalendarPage.js";
import { createContractsPage } from "./ContractsPage.js";
import { createFinancePage } from "./FinancePage.js";
import { createReservationsPage } from "./ReservationsPage.js";
import { createSettingsPage } from "./SettingsPage.js";
import { createSimplePage } from "./SimplePage.js";

export const pageRegistry = {
  dashboard: createDashboardPage,
  clientes: createClientsPage,
  reservas: createReservationsPage,
  calendario: createCalendarPage,
  "calendario-comercial": createCommercialCalendarPage,
  financeiro: createFinancePage,
  contratos: createContractsPage,
  configuracoes: createSettingsPage,
};
