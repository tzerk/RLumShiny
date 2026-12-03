function(input, output, session) {
  options(shiny.maxRequestSize = 30 * 1024^2) # 30MB upload limit


# 1. Reactive state -------------------------------------------------------
  # Central store for all data and analysis state that is shared between
  # observers/renders and mutated by the user across the session.
  values <- reactiveValues(
    ## the imported data as read, never modified after import
    data_primary = NULL,
    ## shadow copy of data_primary reduced to the selected record types;
    ## everything downstream (curve selection, curve plot, analysis) works
    ## on this copy, so curves of an unselected type are temporarily gone
    data_shadow = NULL,
    data_filtered = NULL,
    curve_table = NULL,
    file_extension = NULL,
    args = NULL,
    results = list(),
    ## full RLum.Results from analyse_SAR.CWOSL(plot=FALSE);
    ## patched in-place when the user edits the LxTx table
    sar_result = NULL,
    ## unmodified baseline result (used by the Reset button)
    sar_result_base = NULL,
    ## freshly computed LxTx table (reset on every args change)
    lxtx_table = NULL,
    ## the table actually shown in output$lxtx_hot; updated on
    ## position/settings changes and on Reset, but NOT on user
    ## edits (so rhandsontable never re-renders mid-edit)
    lxtx_active_table = NULL,
    ## per-position user edits; keyed by position index string;
    ## persist for the lifetime of the session
    lxtx_edits = list(),
    ## track the last position to detect position changes
    ## (so we only reset lxtx_active_table on position switch,
    ## not on every args change like signal_integral)
    lxtx_last_position = NULL,
    ## signature of the analysis inputs the current sar_result
    ## was computed from; used to skip redundant re-analysis
    last_args_object = NULL,
    last_args_signal_integral = NULL,
    last_args_background = NULL,
    last_args_mode = NULL,
    last_args_fit_method = NULL,
    last_args_fit_options = NULL,
    last_args_criteria = NULL,
    ## row of the curve table currently shown in the
    ## interactive plot; defaults to the first curve
    selected_curve_row = 1,
    ## record types currently selected in the record-type table;
    ## NULL means "all record types selected"
    selected_record_types = NULL,
    ## uids of curves the user unticked in the curve table; kept separately so
    ## that an individual deselection survives a record-type change (which
    ## rebuilds the curve table from the shadow copy)
    deselected_uids = character(0))

# 3. Core helpers ---------------------------------------------------------
  # Small, self-contained functions used across several sections below.

  ## extract the unique curve identifiers of an RLum.Analysis object
  get_uids <- function(data) {
    vapply(data@records, function(x) x@.uid, character(1))
  }

  ## record types that may actually be selected: all types present in the data,
  ## minus the internal XSYG curves (those whose record type starts with "_")
  available_types <- function() {
    types <- sort(RLumShiny:::get_unique_types(values$data_primary))
    grepv("^_", types, invert = TRUE)
  }

  ## record types to work with: those ticked in the record-type table, or all
  ## available types when nothing has been deselected yet (NULL)
  active_types <- function() {
    types <- values$selected_record_types
    if (is.null(types))
      types <- available_types()
    grepv("^_", types, invert = TRUE)
  }

  ## (Re)build the shadow copy: one RLum.Analysis per aliquot of data_primary,
  ## reduced to the records of the active record types.  data_primary itself is
  ## never touched, so re-ticking a record type restores its curves.
  make_shadow <- function() {
    types <- active_types()
    lapply(values$data_primary, function(x) {
      ## exact comparison on purpose: get_RLum(recordType =) matches globs, and
      ## type names such as "IRSL (PMT)" would not survive that
      keep <- vapply(x@records, function(r) r@recordType %in% types, logical(1))
      if (!any(keep))
        return(NULL)
      Luminescence::get_RLum(object = x, record.id = which(keep), drop = FALSE)
    })
  }

  ## reduce the shadow copy of the currently selected position to the curves
  ## ticked in the curve table; NULL when no curve is left
  filter_curves <- function() {
    pos <- as.integer(input$positions)
    if (is.na(pos) || pos < 1 || pos > length(values$data_shadow))
      return(NULL)
    curves <- values$curve_table
    if (is.null(curves))
      return(NULL)

    if (is.null(values$data_shadow[[pos]]))
      return(NULL)

    selected.idx <- which(curves$SEL)
    if (length(selected.idx) == 0)
      return(NULL)

    Luminescence::get_RLum(object = values$data_shadow[pos],
                           record.id = selected.idx,
                           drop = FALSE)
  }

  ## build the data.frame shown in the rhandsontable used to
  ## (de)select individual curves of the currently selected position; the
  ## choices come from the shadow copy, so curves of an unselected record type
  ## do not appear here at all
  make_curve_table <- function() {
    pos <- as.integer(input$positions)
    shadow <- values$data_shadow
    if (is.na(pos) || pos < 1 || pos > length(shadow))
      return(NULL)
    ## no curve of the selected record types for this aliquot: show an empty
    ## table instead of leaving the one from the previous aliquot/selection
    if (is.null(shadow[[pos]]))
      return(data.frame(ID = integer(0), SEL = logical(0), TYPE = character(0),
                        stringsAsFactors = FALSE))

    records <- shadow[[pos]]@records

    ## restore individual deselections made before the record types changed
    keep <- !vapply(records, function(x) x@.uid %in% values$deselected_uids,
                    logical(1))

    data.frame(
      ID = seq_along(records),
      SEL = keep,
      TYPE = vapply(records, function(x) x@recordType, character(1)),
      stringsAsFactors = FALSE
    )
  }

  ## (Re)build shadow copy, curve table and filtered data from the current
  ## record-type and curve selection.
  refresh_selection <- function() {
    values$data_shadow <- make_shadow()
    values$curve_table <- make_curve_table()
    values$data_filtered <- filter_curves()
    values$selected_curve_row <- 1
  }

  ## analysis object: the curves ticked in the curve table, or - while the curve
  ## table has not been built yet, which is the case for a moment right after an
  ## import - the shadow copy of the current aliquot with all its curves
  analysis_object <- function() {
    selection <- values$data_filtered
    if (!is.null(selection))
      return(selection)

    ## the curve table exists, so nothing is ticked: nothing to analyse
    if (!is.null(values$curve_table))
      return(NULL)

    pos <- as.integer(input$positions)
    shadow <- values$data_shadow
    if (is.null(shadow) || is.na(pos) || pos < 1 || pos > length(shadow))
      return(NULL)
    shadow[pos]
  }

  ## overall RC.Status of a stored result for a given position index, or NULL
  ## when no result has been stored (yet). A position is considered FAILED as
  ## soon as any of its aliquots failed.
  get_position_status <- function(idx) {
    if (idx < 1 || idx > length(values$results))
      return(NULL)
    res <- values$results[[idx]]
    if (is.null(res) || nrow(res) == 0 || !"RC.Status" %in% colnames(res))
      return(NULL)
    st <- res$RC.Status[!is.na(res$RC.Status)]
    if (length(st) == 0)
      return(NULL)
    if (any(toupper(st) == "FAILED"))
      "FAILED" else "OK"
  }

  ## classify the type of a rejection criterion value
  rejection_type <- function(x) {
    if (is.logical(x)) "logical" else if (is.numeric(x)) "numeric" else "character"
  }

  ## valid reference names (e.g. "Natural", "R1", "R2") are simply the unique
  ## values of the "Name" column of the LxTx table, which is exactly the source
  ## analyse_SAR.CWOSL() itself uses. Before any analysis has run there is no
  ## LxTx table yet, so fall back to the single "Natural" reference.
  get_reference_labels <- function() {
    tbl <- values$lxtx_table
    if (is.null(tbl) || !"Name" %in% colnames(tbl) || nrow(tbl) == 0)
      return(c("Natural"))
    sort(unique(tbl$Name))
  }


# 4. Random seed handling -------------------------------------------------
  ## fixed random seed (NULL when not fixing the seed)
  fixed_seed <- reactiveVal(NULL)

  ## return the seed to use, or NULL if the seed is not fixed
  get_seed <- function() {
    if (isTRUE(input$fix_seed) && !is.null(fixed_seed()))
      fixed_seed()
    else
      NULL
  }

  ## when the "Fix random seed" box is checked, generate a seed once (via
  ## runif) and keep it until the box is checked again; when unchecked, clear it
  observeEvent(input$fix_seed, {
    if (isTRUE(input$fix_seed)) {
      seed <- round(runif(1, 0, 10000))
      fixed_seed(seed)
      updateNumericInput(session, "seed_value", value = seed)
    } else {
      fixed_seed(NULL)
    }
  })

  ## a user-entered seed in the Method panel overrides the generated one, but
  ## only takes effect while the box is checked
  observeEvent(input$seed_value, {
    if (isTRUE(input$fix_seed) && !is.na(input$seed_value))
      fixed_seed(input$seed_value)
  })


# 5. Rejection criteria ---------------------------------------------------
  ## default rejection criteria as used by analyse_SAR.CWOSL()
  rejection_defaults <- list(
    recycling.ratio = 10,
    recuperation.rate = 10,
    palaeodose.error = 10,
    testdose.error = 10,
    sn.ratio = NA_real_,
    exceed.max.regpoint = FALSE,
    consider.uncertainties = FALSE,
    recuperation_reference = "Natural",
    sn_reference = "Natural"
  )

  ## rejection criteria currently applied (defaults at start, replaced by the
  ## user via the "Apply rejection criteria" button)
  active_criteria <- reactiveVal(rejection_defaults)

  ## build a native, type-appropriate input widget for each criterion so the
  ## user gets a checkbox (logical), numeric field (numeric), dropdown for the
  ## reference criteria or a free text field (character)
  output$rejection_criteria <- renderUI({
    crit <- active_criteria()
    is_reference <- names(crit) %in% c("recuperation_reference", "sn_reference")
    ## values$lxtx_table is read here so the dropdown re-renders (and its
    ## choices follow the current position) whenever a fresh LxTx table is
    ## produced; get_reference_labels() reads the same table.
    assert_lxtx <- values$lxtx_table
    ref_choices <- get_reference_labels()
    inputs <- lapply(names(crit), function(nm) {
      val <- crit[[nm]]
      input_id <- paste0("crit_", nm)
      ## numeric criteria can be switched off entirely by setting them to NA,
      ## which is the native "do not apply" mechanism of analyse_SAR.CWOSL()
      ## (a NA threshold passes the criterion); expose this with a checkbox
      noapply_id <- paste0("crit_noapply_", nm)
      widget <- switch(
        rejection_type(val),
        logical = {
          ## logical criteria get a main checkbox plus a "do not apply" one;
          ## checking the latter forces the criterion into its inactive state,
          ## which differs per criterion: exceed.max.regpoint can be set to NA
          ## (the package's native skip), whereas consider.uncertainties must
          ## remain a logical scalar (NA is rejected by the validator), so its
          ## inactive value is FALSE.
          noapply_checked <- if (nm == "exceed.max.regpoint")
            is.na(val) else !isTRUE(val)
          div(class = "crit-noapply-logical",
              checkboxInput(input_id, NULL, value = isTRUE(val)),
              checkboxInput(noapply_id, "do not apply",
                            value = noapply_checked))
        },
        numeric = div(class = "crit-noapply",
                      numericInput(input_id, NULL, value = val,
                                   min = 0, step = 1),
                      checkboxInput(noapply_id, "do not apply",
                                    value = is.na(val))),
        character = if (is_reference[match(nm, names(crit))])
          selectInput(input_id, NULL,
                      choices = ref_choices,
                      selected = as.character(val))
        else
          textInput(input_id, NULL, value = as.character(val))
      )
      fluidRow(
        column(width = 5, tags$label(class = "control-label", nm)),
        column(width = 7, widget)
      )
    })
    ## when a "do not apply" box is checked, grey out / disable the field next
    ## to it so it is obvious the criterion is not applied: a number for the
    ## numeric criteria, a checkbox for the logical ones
    tagList(
      do.call(tagList, inputs),
      tags$script(HTML(
        "$(function() {
           $('.crit-noapply').each(function() {
             var box = $(this).find('input[type=\"checkbox\"]');
             var num = $(this).find('input[type=\"number\"]');
             var sync = function() {
               var on = box.is(':checked');
               num.prop('disabled', on);
               if (on) num.val('');
             };
             box.on('change', sync);
             sync();
           });
           $('.crit-noapply-logical').each(function() {
             var main = $(this).find('input[type=\"checkbox\"]').first();
             var noapply = $(this).find('input[type=\"checkbox\"]').last();
             var sync = function() {
               main.prop('disabled', noapply.is(':checked'));
             };
             noapply.on('change', sync);
             sync();
           });
         });"
      ))
    )
  })

  ## apply the user-edited rejection criteria
  observeEvent(input$apply_criteria, {
    crit <- list()
    for (nm in names(active_criteria())) {
      val <- input[[paste0("crit_", nm)]]
      ## a numeric criterion with the "do not apply" box checked is set to NA
      noapply <- input[[paste0("crit_noapply_", nm)]]
      crit[[nm]] <- switch(
        rejection_type(active_criteria()[[nm]]),
        logical = if (isTRUE(noapply))
          if (nm == "exceed.max.regpoint") NA else FALSE
        else
          isTRUE(val),
        numeric = if (isTRUE(noapply) || is.null(val) || is.na(val))
          NA_real_ else as.numeric(val),
        character = as.character(val)
      )
    }
    active_criteria(crit)
    ## Re-run the analysis over all positions with the newly applied criteria
    ## so every value is updated (not just the currently selected position).
    run_batch_analysis(crit)
  })


# 5.1 Load example data / Reset ------------------------------------------
  ## Reset the app to its start state: no data loaded, no results and all
  ## input controls back to their defaults.
  resetAll <- function() {
    ## clear all data/analysis state
    values$data_primary       <- NULL
    values$data_shadow        <- NULL
    values$data_filtered      <- NULL
    values$curve_table        <- NULL
    values$deselected_uids    <- character(0)
    values$file_extension     <- NULL
    values$results            <- list()
    values$sar_result         <- NULL
    values$sar_result_base    <- NULL
    values$lxtx_table         <- NULL
    values$lxtx_active_table  <- NULL
    values$lxtx_edits         <- list()
    values$lxtx_last_position <- NULL
    values$last_args_object  <- NULL
    values$last_args_signal_integral  <- NULL
    values$last_args_background <- NULL
    values$last_args_mode <- NULL
    values$last_args_fit_method <- NULL
    values$last_args_fit_options<- NULL
    values$last_args_criteria <- NULL
    ## the assembled analysis/plot arguments; must be cleared too, otherwise the
    ## analysis observer sees the stale previous object and re-runs
    ## analyse_SAR.CWOSL on the old data after a reset / re-load
    values$args               <- NULL
    values$selected_curve_row  <- 1
    values$selected_record_types <- NULL
    values$all_positions       <- NULL

    ## reset reactive state
    fixed_seed(NULL)
    active_criteria(rejection_defaults)

    ## restore every input control to its default (start state) value
    updateSliderInput(session, "signal_integral", value = c(1, 5))
    updateCheckboxInput(session, "sub_bg_integral", value = TRUE)
    updateSliderInput(session, "background_integral",
                      value = c(900, 1000), min = 1, max = 1000)
    updateRadioButtons(session, "mode", selected = "interpolation")
    updateCheckboxInput(session, "fit_force_through_origin", value = FALSE)
    updateSelectInput(session, "fit_method", selected = "SSE")
    updateSelectInput(session, "fit_weights", selected = "inverse_var")
    updateNumericInput(session, "n_MC", value = 100)
    updateCheckboxInput(session, "fix_seed", value = FALSE)
    updateNumericInput(session, "seed_value", value = 1)
    updateTextInput(session, "main", value = "")
    updateCheckboxInput(session, "abanico_mark", value = TRUE)
    updateCheckboxInput(session, "logx", value = FALSE)
    updateCheckboxInput(session, "logy", value = FALSE)
    updateCheckboxInput(session, "showlegend", value = TRUE)
    updateCheckboxInput(session, "showrug", value = TRUE)
    updateSliderInput(session, "cex", value = 1.4)
  }

  ## Load the bundled example data set (or startData from the global
  ## environment if present, mirroring the former start-up behaviour).  This
  ## reproduces the state a file upload would set up.
  loadExampleData <- function() {
    if ("startData" %in% names(.GlobalEnv)) {
      object <- startData
    } else {
      object <- Luminescence::Risoe.BINfileData2RLum.Analysis(
        CWOSL.SAR.Data, pos = 1:2)
    }

    values$file_extension   <- "binx"
    values$data_primary     <- object
    values$results          <- list()
    values$data_shadow      <- NULL
    values$data_filtered    <- NULL
    values$curve_table      <- NULL
    values$deselected_uids  <- character(0)
    values$lxtx_edits       <- list()
    values$lxtx_active_table <- NULL
    values$lxtx_last_position <- NULL

    valid.records <- tryCatch(
      Luminescence::get_RLum(object = values$data_primary[[1]],
                             recordType = c("^OSL", "^IRSL")),
      error = function(e) NULL)
    if (length(valid.records) > 0) {
      max.channels <- max(vapply(valid.records, nrow, FUN.VALUE = numeric(1)))
      updateSliderInput(
        session, "background_integral",
        value = c(max(max.channels - 100, 10), max.channels),
        max = max.channels)
    }
  }

  ## "Load example data" button
  observeEvent(input$load_example, {
    resetAll()
    loadExampleData()
  })

  ## "Reset" button
  observeEvent(input$reset_app, {
    resetAll()
  })


# # 6. Aliquot status indicators ------------------------------------------
  ## build a small coloured clickable circle showing the aliquot status for the
  ## bottom status bar; coloured by RC.Status (light green for OK, light red
  ## for FAILED, grey when no result yet) with just the aliquot number inside.
  ## Clicking a circle jumps to that aliquot/position.
  aliquot_dot <- function(idx, status, selected = FALSE) {
    cls <- if (is.null(status) || is.na(status)) "aliquot-none" else
      if (status == "OK") "aliquot-ok" else "aliquot-fail"
    if (selected) cls <- paste(cls, "aliquot-selected")
    tags$span(
      class = paste("aliquot-btn", cls),
      `data-aliquot` = idx,
      onclick = sprintf("Shiny.setInputValue('aliquot_jump', %d, {priority: 'event'});",
                        idx),
      idx
    )
  }

  ## build a coloured aliquot status button for the currently selected aliquot;
  ## coloured by RC.Status with an OK/Failed icon and an "Aliquot: #n" label
  aliquot_button <- function(idx, status) {
    cls <- if (is.null(status) || is.na(status)) "aliquot-none" else
      if (status == "OK") "aliquot-ok" else "aliquot-fail"
    icon_name <- if (is.null(status) || is.na(status)) "circle-question" else
      if (status == "OK") "circle-check" else "circle-xmark"
    tags$span(
      class = paste("aliquot-btn-current", cls),
      icon(icon_name),
      paste0("Aliquot: #", idx)
    )
  }

  ## coloured button for the currently selected aliquot/position, shown right
  ## below the data import field
  output$currentAliquot <- renderUI({
    req(values$all_positions, input$positions)
    pos <- as.integer(input$positions)
    if (length(pos) != 1 || is.na(pos) || pos > length(values$all_positions))
      return(NULL)
    div(class = "current-aliquot",
        aliquot_button(pos, get_position_status(pos)))
  })

  ## full-width gray bar at the bottom of the sidebar showing the status of
  ## every aliquot/position
  output$aliquotBar <- renderUI({
    req(values$all_positions, input$positions)
    n <- length(values$all_positions)
    cur <- as.integer(input$positions)
    btns <- lapply(seq_len(n), function(i)
      aliquot_dot(i, get_position_status(i), selected = (i == cur)))
    div(class = "aliquot-bar", btns)
  })

  ## clicking an aliquot circle in the status bar jumps to that position
  observeEvent(input$aliquot_jump, {
    req(values$all_positions, input$positions)
    n <- length(values$all_positions)
    val <- min(max(as.integer(input$aliquot_jump), 1), n)
    if (val != as.integer(input$positions))
      updateNumericInput(session, "positions", value = val)
  })


# 7. Data import ----------------------------------------------------------
  # Read in the uploaded XSYG/BIN/BINX file (DATA SET 1).
  observeEvent(input$file, {
    inFile <- input$file
    if (is.null(inFile))
      return(NULL) # if no file was uploaded return NULL

    values$file_extension <- tolower(tools::file_ext(inFile$name))
    values$data_primary <- switch(
      values$file_extension,
      "xsyg" = Luminescence::read_XSYG2R(
        file = inFile$datapath,
        fastForward = TRUE,
        verbose = FALSE),
      "bin" = Luminescence::read_BIN2R(
        file = inFile$datapath,
        fastForward = TRUE,
        verbose = FALSE),
      "binx" = Luminescence::read_BIN2R(
        file = inFile$datapath,
        fastForward = TRUE,
        verbose = FALSE))

    ## ensure results are reset when a new file is loaded
    values$results <- list()
    values$data_shadow <- NULL
    values$data_filtered <- NULL
    values$curve_table <- NULL
    values$deselected_uids <- character(0)

    ## reset per-position LxTx edits and related state so edits made on the
    ## previously loaded file are not carried over to the new file
    values$lxtx_edits <- list()
    values$lxtx_active_table <- NULL
    values$lxtx_last_position <- NULL

    RLumShiny:::tryNotify(valid.records <- Luminescence::get_RLum(
      object = values$data_primary[[1]], recordType = c("^OSL", "^IRSL")))
    if (length(valid.records) == 0) {
      return(NULL)
    }
    max.channels <- max(vapply(valid.records, nrow, FUN.VALUE = numeric(1)))
    updateSliderInput(
      session, "background_integral",
      value = c(max(max.channels - 100, 10), max.channels),
      max = max.channels)
  })


# 8. Curve selection & inspection -----------------------------------------
  # Position and record-type controls, the (de)select-curves table, and the
  # interactive single-curve plot.

  ## (re)build the shadow copy, the curve table and the filtered data when the
  ## position changes OR when a data set is (re)loaded.  It must run on data
  ## loads as well as on position changes: reloading a file (e.g. the example
  ## data) does not change input$positions, so a position-only observer would
  ## leave values$data_shadow and values$curve_table at their previous state.
  observe({
    req(input$positions, values$data_primary)
    refresh_selection()
  })

  ## (re)build the shadow copy and the curve table when the record types change:
  ## curves of a record type that is not ticked disappear from the curve table
  ## ("temporarily removed") and become unavailable for selection again as soon
  ## as the type is ticked again, because data_primary is left untouched.
  observeEvent(input$recordTypes, {
    ## Skip programmatic re-renders (load/reload events with no real edits),
    ## mirroring the guard used for the curves table.
    chg <- input$recordTypes$changes
    if (is.null(chg) || is.null(chg$event) || is.null(chg$changes))
      return(NULL)

    res <- RLumShiny:::rhandsontable_workaround(input$recordTypes)
    if (is.null(res))
      return(NULL)

    ## record which record types are currently selected
    values$selected_record_types <- res$TYPE[res$SEL]
    refresh_selection()
  })

  ## The rhandsontable is (re)rendered whenever a new file is loaded or the
  ## currently selected position/record types change. Its "SEL" column takes
  ## over the role previously fulfilled by the curve checkboxes: only the
  ## curves with SEL == TRUE are kept in the filtered object.
  observeEvent(input$curves, {
    ## Skip programmatic re-renders (e.g. triggered by a position switch).
    ## rhandsontable reports a load/reload as an "afterChange" event with
    ## changes == NULL (there are no real cell edits), so the data was already
    ## computed by the position/record-type observer. Recomputing here would
    ## replace values$data_filtered with a distinct object and make the main
    ## analysis observer's identity guard fail, running analyse_SAR twice.
    ## (The curve table indexes the shadow copy, so a stale table cannot leak
    ## curves of an unselected record type back into the analysis.)
    chg <- input$curves$changes
    if (is.null(chg) || is.null(chg$event) || is.null(chg$changes))
      return(NULL)

    res <- RLumShiny:::rhandsontable_workaround(input$curves)
    if (is.null(res))
      return(NULL)

    values$curve_table <- res

    ## remember the deselected curves by uid so the selection follows the
    ## curves when the record-type selection rebuilds the curve table
    pos <- as.integer(input$positions)
    shadow <- values$data_shadow[[pos]]
    if (!is.null(shadow)) {
      uids <- get_uids(shadow)
      ## the curve table is the reference here, so an edit on a row that no
      ## longer exists in the shadow copy cannot be interpreted and is ignored
      if (length(uids) == nrow(res))
        values$deselected_uids <- uids[!res$SEL]
    }

    values$data_filtered <- filter_curves()
  })

  ## prev/next buttons and direct numeric entry to select the position
  output$positions <- renderUI({
    if (is.null(values$data_primary))
      return(NULL)
    values$all_positions <- RLumShiny:::get_unique_positions(values$data_primary)
    n <- length(values$all_positions)
    div(
      ## prev/next buttons pinned to the numeric input, centered between them;
      ## the input shares the button height
      div(class = "positions-row",
          actionButton("pos_prev", icon("arrow-left", lib = "font-awesome"),
                       style = "padding: 0;"),
          div(id = "positions_direct_wrapper",
              numericInput("positions", NULL,
                           value = 1, min = 1, max = max(n, 1), step = 1,
                           width = "80px"),
              style = "flex: 0 0 auto; margin: 0 8px; text-align: center; display: flex; align-items: center;"
          ),
          actionButton("pos_next", icon("arrow-right", lib = "font-awesome"),
                       style = "padding: 0;")
      ),
      ## text showing the total number of aliquots
      div(class = "positions-total",
          paste0("(total: ", n, " aliquots)"),
          style = "margin: 4px 0 0 0; text-align: center; font-size: 12px; color: #888;")
    )
  })

  observeEvent(input$pos_prev, {
    updateNumericInput(session, "positions",
                       value = max(as.numeric(input$positions) - 1, 1))
  })

  observeEvent(input$pos_next, {
    updateNumericInput(session, "positions",
                       value = min(as.numeric(input$positions) + 1, length(values$all_positions)))
  })

  ## selecting a position by typing it directly; restrict to existing positions
  observeEvent(input$positions, {
    req(input$positions)
    n <- length(values$all_positions)
    val <- as.integer(input$positions)
    if (is.na(val)) {
      updateNumericInput(session, "positions", value = 1)
      return(NULL)
    }
    ## clamp to the range of existing positions
    val <- min(max(val, 1), n)
    if (val != as.integer(input$positions))
      updateNumericInput(session, "positions", value = val)
  })

  ## record types rendered as a compact table with an Include column;
  ## exactly three rows are shown before a vertical scrollbar appears
  output$recordTypes <- renderRHandsontable({
    if (is.null(values$data_primary))
      return(NULL)
    types <- available_types()
    sel <- values$selected_record_types
    df <- data.frame(
      SEL = if (is.null(sel)) rep(TRUE, length(types)) else types %in% sel,
      TYPE = types,
      stringsAsFactors = FALSE
    )

    ## height for three visible rows plus the table header
    row_px    <- 23L
    header_px <- 30L
    height    <- 3L * row_px + header_px

    rhandsontable(df,
                  height = height,
                  colHeaders = c("Incl.", "Type"),
                  rowHeaders = NULL,
                  stretchH = "all",
                  width = "100%") |>
      ## use the positional index: the custom "Incl."/"Type" colHeaders make
      ## hot_col() unable to resolve "TYPE" by name (get1index error)
      rhandsontable::hot_col(2, readOnly = TRUE) |>
      rhandsontable::hot_table(highlightRow = FALSE)
  })

  ## (de)select individual curves via an editable table
  output$curves <- renderRHandsontable({
    req(input$positions, values$curve_table)
    ## nothing to select when no curve of the selected record types is left;
    ## the empty table is rendered as blank (a widget renderer cannot return
    ## arbitrary HTML)
    if (nrow(values$curve_table) == 0)
      return(NULL)

    ## match the height of the individual curve plot window; with more rows
    ## than fit in that height the surplus is reached via a scrollbar
    height <- 320

    rhandsontable(values$curve_table,
                  height = height,
                  colHeaders = c("ID", "SEL", "TYPE"),
                  rowHeaders = NULL,
                  selectCallback = TRUE,
                  stretchH = "all",
                  width = "100%") |>
      hot_col("ID", readOnly = TRUE) |>
      hot_col("TYPE", readOnly = TRUE) |>
      hot_table(highlightRow = TRUE)
  })

  ## clicking a row in the curve table shows the corresponding curve as an
  ## interactive plotly plot; until the first click the first curve is shown
  observeEvent(input$curves_select, {
    if (!is.null(input$curves_select$select$r))
      values$selected_curve_row <- input$curves_select$select$r
  })

  output$curve_plot <- plotly::renderPlotly({
    req(input$positions, values$data_shadow)
    pos <- as.integer(input$positions)
    shadow <- values$data_shadow
    if (pos > length(shadow) || is.null(shadow[[pos]]))
      return(NULL)

    row <- values$selected_curve_row
    ## fall back to the first curve if the stored row is not selectable
    if (is.null(row) || row < 1 ||
        row > length(shadow[[pos]]@records))
      row <- 1
    curve <- shadow[[pos]]@records[[row]]

    ## combine the two log checkboxes into plot_RLum's log argument
    log_axis <- paste0(ifelse(input$curve_logx, "x", ""),
                       ifelse(input$curve_logy, "y", ""))

    p <- Luminescence::plot_RLum(
      object = curve,
      log = log_axis,
      norm = input$curve_norm,
      interactive = TRUE,
      .shiny = TRUE) |>
      layout(
        plot_bgcolor  = "rgba(0,0,0,0)",
        paper_bgcolor = "rgba(0,0,0,0)"
      )
    p
  })


# 9. Analysis pipeline ----------------------------------------------------
  # Assemble the analysis arguments, keep the background integral from
  # overlapping the signal integral, and run analyse_SAR.CWOSL(plot = FALSE)
  # once per genuine change. Also handles the "Analyze all" / "Clear results"
  # batch actions.

  ## collect all analyse_SAR.CWOSL(), fit_DoseResponseCurve() and plotting
  ## arguments from the current input values into a single args list
  observe({
    req(input$positions)
    req(input$curves)

    ## background integral subtraction
    if (input$sub_bg_integral)
      background_integral <- input$background_integral[1]:input$background_integral[2]
    else
      background_integral <- NA

    values$args <- list(
      # analyse_SAR.CWOSL arguments
      object = analysis_object(),
      signal_integral = input$signal_integral[1]:input$signal_integral[2],
      background_integral = background_integral,
      rejection.criteria = active_criteria(),
      verbose = FALSE,
      # fit_DoseResponseCurve arguments
      mode = input$mode,
      fit.method = input$fit_method,
      fit.force_through_origin = input$fit_force_through_origin,
      fit.weights = input$fit_weights,
      n.MC = input$n_MC,
      # plot_DoseResponseCurve arguments
      legend = input$showlegend,
      legend.pos = input$legend_pos,
      density_rug = input$showrug,
      # generic plot arguments
      log = paste0("", ifelse(input$logx, "x", ""), ifelse(input$logy, "y", "")),
      main = if (nchar(input$main) > 0) input$main else NULL,
      cex = input$cex,
      trim_channels = TRUE,
      plot_onePage = TRUE
    )
  })

  ## background integral cannot overlap with signal integral
  observeEvent(input$signal_integral, {
    updateSliderInput(inputId = "background_integral",
                      min = max(input$signal_integral) + 1)
  })

  ## Single observer that runs analyse_SAR.CWOSL(plot = FALSE) once per genuine
  ## position/settings change.  It stores the full RLum.Results object so
  ## output$main_plot can call .plot_SAR.CWOSL() directly, and extracts the
  ## LxTx table for the editable rhandsontable below the plot.
  observe({
    req(values$args)
    ## Never run the analysis while no data is loaded.  This is a safety net
    ## after a Reset: even if a stale values$args or a lingering position/curve
    ## input were to re-trigger this observer, it must not re-populate
    ## values$sar_result / values$results with previously analysed data.
    req(values$data_primary)
    ## nothing to analyse when no curve is selected: drop the stale result so
    ## the plot and the LxTx table do not show the previous selection
    if (is.null(values$args$object)) {
      values$sar_result <- NULL
      values$lxtx_table <- NULL
      values$lxtx_active_table <- NULL
      return(NULL)
    }

    ## Content-based guard: values$args is rebuilt as a fresh list() object on
    ## every relevant input change, and some of those rebuilds leave the actual
    ## analysis inputs identical (e.g. a re-render of the hot tables).  The main
    ## observer therefore fires on every rebuild, causing analyse_SAR.CWOSL to
    ## run repeatedly.  We compare a compact signature of the analysis-relevant
    ## inputs and skip re-analysis when nothing meaningful has changed.
    full_args       <- values$args
    full_args$plot  <- FALSE
    sig <- c(
      object           = identical(full_args$object, values$last_args_object),
      signal_integral  = identical(full_args$signal_integral,
                                   values$last_args_signal_integral),
      background       = identical(full_args$background_integral,
                                   values$last_args_background),
      mode             = identical(full_args$mode, values$last_args_mode),
      fit_method       = identical(full_args[["fit.method"]],
                                   values$last_args_fit_method),
      fit_options      = identical(
        list(
          force_through_origin = full_args[["fit.force_through_origin"]],
          weights             = full_args[["fit.weights"]],
          n.MC                = full_args[["n.MC"]]
        ),
        values$last_args_fit_options),
      criteria         = identical(full_args$rejection.criteria,
                                   values$last_args_criteria)
    )
    if (all(sig)) return(NULL)

    ## Record the signature that this analysis was computed from.
    values$last_args_object           <- full_args$object
    values$last_args_signal_integral  <- full_args$signal_integral
    values$last_args_background       <- full_args$background_integral
    values$last_args_mode             <- full_args$mode
    values$last_args_fit_method       <- full_args[["fit.method"]]
    values$last_args_fit_options      <- list(
      force_through_origin = full_args[["fit.force_through_origin"]],
      weights             = full_args[["fit.weights"]],
      n.MC                = full_args[["n.MC"]]
    )
    values$last_args_criteria         <- full_args$rejection.criteria

    seed <- get_seed()
    if (!is.null(seed)) set.seed(seed)

    full_result <- withProgress(
      message = "Analysing SAR CWOSL data",
      detail  = "Fitting dose response curve ...",
      min = 0, max = 1, value = 0.5,
      expr = RLumShiny:::tryNotify(do.call(analyse_SAR.CWOSL, full_args))
    )
    if (!inherits(full_result, "RLum.Results")) {
      ## the run failed (e.g. a curve selection that is not a valid SAR
      ## sequence): drop the previous result instead of leaving a stale plot and
      ## LxTx table that no longer match the selection
      values$sar_result <- NULL
      values$lxtx_table <- NULL
      values$lxtx_active_table <- NULL
      return(NULL)
    }

    ## Store both the live result (may later be patched by user edits) and the
    ## unmodified baseline (used to restore on Reset).
    values$sar_result      <- full_result
    values$sar_result_base <- full_result

    ## Persist results per position for the summary tables.
    for (pos in full_result$data$POS) {
      if (is.na(pos)) next()
      idx <- match(pos, values$all_positions)
      isolate(values$results[[idx]] <- full_result$data[full_result$data$POS == pos, ])
    }

    ## Extract the LxTx table for the rhandsontable.
    tbl <- Luminescence::get_RLum(full_result, data.object = "LnLxTnTx.table")
    tbl <- tbl[, setdiff(colnames(tbl), "UID"), drop = FALSE]
    values$lxtx_table <- tbl

    ## Restore the stored edits for the current position (if any) so that both
    ## the table widget and the plot reflect them.  This runs after any fresh
    ## analysis of the current position - on a position change AND on a settings
    ## change that re-analyses the same position (e.g. changing signal_integral).
    current_pos <- isolate(as.integer(input$positions))
    pos_key <- as.character(current_pos)
    stored_edits <- isolate(values$lxtx_edits[[pos_key]])

    ## Only reset lxtx_active_table when the position actually changes;
    ## on a settings change for the same position the widget already holds the edits.
    if (is.null(values$lxtx_last_position) || values$lxtx_last_position != current_pos) {
      values$lxtx_active_table <- stored_edits %||% tbl
      values$lxtx_last_position <- current_pos
    }

    ## If there are stored edits for this position, apply them to the freshly
    ## computed sar_result so the plot reflects them (regardless of whether the
    ## position changed or only the settings did).
    if (!is.null(stored_edits)) {
        lxtx_full <- full_result@data$LnLxTnTx.table
        for (col in intersect(colnames(stored_edits), colnames(lxtx_full)))
        lxtx_full[[col]] <- stored_edits[[col]]
        full_result@data$LnLxTnTx.table <- lxtx_full

        ## Refit the DRC with the stored edits.
        fit_result_restored <- withProgress(
          message = "Refitting dose response curve",
          detail  = "Running Monte-Carlo simulation ...",
          min = 0, max = 1, value = 0.5,
          expr = tryCatch(
            fit_DoseResponseCurve(
              object = data.frame(
                Dose = stored_edits$Dose,
                LxTx = stored_edits$LxTx,
                LxTx.Error = stored_edits$LxTx.Error),
              mode = values$args$mode %||% "interpolation",
              fit.method = values$args[["fit.method"]] %||% "SSE",
              fit.force_through_origin = values$args[["fit.force_through_origin"]] %||% FALSE,
              fit.weights = values$args[["fit.weights"]] %||% "inverse_var",
              n.MC = values$args[["n.MC"]] %||% 100,
              verbose = FALSE,
              txtProgressBar = FALSE
            ),
            error = function(e) NULL
          )
        )

        if (inherits(fit_result_restored, "RLum.Results")) {
          de_data_restored <- Luminescence::get_RLum(fit_result_restored)
          full_result@data$.plot.data[[1]]$GC.fit <- fit_result_restored
          de_cols <- intersect(c("De", "De.Error", ".De.plot", ".De.raw"),
                               colnames(de_data_restored))
          for (col in de_cols)
            full_result@data$data[[col]] <- de_data_restored[[col]][1]
        }

        values$sar_result <- full_result
    }
  })

  ## centered "Please load data" placeholder filling the plot area; shown only
  ## while no data is loaded (empty start state / after a reset)
  output$emptyState <- renderUI({
    if (!is.null(values$data_primary))
      return(NULL)
    div(class = "empty-state",
        "Please load data")
  })

  ## output$main_plot re-renders whenever the analysis result changes OR any of
  ## the Plot-tab fields changes, since it reads values$sar_result (reactive) and
  ## builds its plot arguments directly from the current plot inputs.
  output$main_plot <- renderPlot({
    req(values$sar_result)
    seed <- get_seed()
    if (!is.null(seed)) set.seed(seed)

    ## Assemble plot-only arguments from the current Plot-tab inputs so that
    ## changing them (title, axes, legend, scaling) redraws the plot immediately.
    plot_args <- list(
      legend = input$showlegend,
      legend.pos = input$legend_pos,
      density_rug = input$showrug,
      log = paste0(ifelse(input$logx, "x", ""), ifelse(input$logy, "y", "")),
      main = if (nchar(input$main) > 0) input$main else NULL,
      cex = input$cex
    )
    plot_args <- Filter(Negate(is.null), plot_args)

    do.call(Luminescence:::.plot_SAR.CWOSL,
            c(list(results      = values$sar_result,
                   plot_onePage = TRUE),
              plot_args))
  })

  ## Run analyse_SAR.CWOSL() over every position with the given rejection
  ## criteria and store the per-position results.  It reads the remaining
  ## analysis inputs from values$args but always overrides object and
  ## rejection.criteria with the passed values, so it can be driven with
  ## criteria that are newer than the last values$args rebuild.  A local copy
  ## is used so values$args is never mutated (which would retrigger the main
  ## observer and cause an unnecessary single-position re-analysis).
  run_batch_analysis <- function(criteria) {
    req(values$data_primary, values$args)
    ## all aliquots reduced to the selected record types; the per-curve
    ## selection of the currently shown aliquot does not apply to a batch run.
    ## Fall back to the bare object only while the shadow copy is not built yet.
    object <- values$data_shadow %||% values$data_primary
    if (length(object) == 0)
      return(NULL)

    seed <- get_seed()
    if (!is.null(seed)) set.seed(seed)

    all_args        <- values$args
    all_args$object <- object
    all_args$rejection.criteria <- criteria
    all_args$plot   <- FALSE

    ## Analyse each position individually inside a progress bar so the user
    ## gets live feedback while every aliquot is being processed (the DRC fit
    ## with its Monte-Carlo simulation is the slow step).  The stored results
    ## are the per-position rows, exactly as before.
    positions <- values$all_positions
    withProgress(
      message = "Analyzing all aliquots",
      detail  = "Fitting dose response curves ...",
      min = 0, max = length(positions),
      expr = {
        for (idx in seq_along(positions)) {
          incProgress(1, detail = paste0("Fitting dose response curve ",
                                         idx, "/", length(positions),
                                         " (aliquot #", positions[idx], ")"))
          pos_args        <- all_args
          ## skip aliquots that have no records of the selected record types
          if (is.null(pos_args$object[[idx]]) ||
              length(pos_args$object[[idx]]@records) == 0)
            next
          pos_args$object <- pos_args$object[idx]
          res <- RLumShiny:::tryNotify(do.call(analyse_SAR.CWOSL, pos_args))
          if (inherits(res, "RLum.Results"))
            values$results[[idx]] <- res$data[res$data$POS == positions[idx], ]
        }
      }
    )
    invisible(NULL)
  }

  ## batch run over all positions
  observeEvent(input$analyze_all, {
    run_batch_analysis(active_criteria())
  })

  ## clear all stored results and reset the calculation
  observeEvent(input$clear_results, {
    values$results <- list()
  })



# 10. LxTx table editing --------------------------------------------------
  # Render the editable LxTx table below the main plot, apply user edits
  # (persisting them, refitting the DRC and patching sar_result), and the
  # Reset button that restores the freshly computed values.

  ## Step 2: render the LxTx table as an editable rhandsontable.
  ## Renders from lxtx_active_table only - NOT from lxtx_edits directly -
  ## so that user edits do not cause a re-render (which would reset scroll
  ## position and selected cell).  Vertical scrollbar beyond 10 rows;
  ## horizontal scrollbar beyond 8 columns (stretchH = "none").
  output$lxtx_hot <- rhandsontable::renderRHandsontable({
    req(values$lxtx_active_table)
    tbl <- values$lxtx_active_table

    row_px    <- 23L
    header_px <- 30L
    height <- if (nrow(tbl) > 10L) 10L * row_px + header_px else NULL

    rhandsontable::rhandsontable(tbl,
                                 rowHeaders  = NULL,
                                 height      = height,
                                 stretchH    = "none") |>
      ## only the "Dose" column is user-editable; everything else is read-only
      rhandsontable::hot_cols(readOnly = TRUE) |>
      rhandsontable::hot_col("Dose", readOnly = FALSE) |>
      rhandsontable::hot_table(highlightRow = TRUE)
  })

  ## Step 3: when the user edits a cell, persist the change, refit the DRC,
  ## and patch values$sar_result so the main plot re-renders automatically.
  ## "afterLoadData" events (programmatic re-renders) are skipped to avoid loops.
  observeEvent(input$lxtx_hot, {
    event <- input$lxtx_hot$changes$event
    if (is.null(event) || event == "afterLoadData") return(NULL)

    res <- RLumShiny:::rhandsontable_workaround(input$lxtx_hot)
    if (is.null(res)) return(NULL)

    ## Let analyse_SAR.CWOSL() recompute the dose-derived columns (Dose, Name
    ## and Repeated) with the edited dose points, so we keep the package's own
    ## logic for the "Repeated" flags rather than re-deriving them here.
    re_args <- values$args
    re_args$dose.points    <- res$Dose
    re_args$plot           <- FALSE
    re_args$onlyLxTxTable  <- TRUE
    re_result <- tryCatch(do.call(analyse_SAR.CWOSL, re_args),
                          error = function(e) NULL)
    if (inherits(re_result, "RLum.Results")) {
      fresh <- Luminescence::get_RLum(re_result, data.object = "LnLxTnTx.table")
      fresh <- fresh[, setdiff(colnames(fresh), "UID"), drop = FALSE]
      ## Carry over the user-edited LxTx/LxTx.Error (identical to the fresh
      ## table's, since the user only edits the Dose column) and use the
      ## package-computed Name/Repeated/Dose.
      res <- fresh
      values$lxtx_active_table <- fresh
    }

    ## Persist edits for this position for the rest of the session.
    pos_key <- as.character(as.integer(input$positions))
    values$lxtx_edits[[pos_key]] <- res

    ## Refit the dose-response curve with the (possibly modified) LxTx values.
    fit_result <- withProgress(
      message = "Refitting dose response curve",
      detail  = "Running Monte-Carlo simulation ...",
      min = 0, max = 1, value = 0.5,
      expr = tryCatch(
        fit_DoseResponseCurve(
          object         = data.frame(Dose = res$Dose,
                                      LxTx = res$LxTx,
                                      LxTx.Error = res$LxTx.Error),
          mode           = values$args$mode %||% "interpolation",
          fit.method     = values$args[["fit.method"]] %||% "SSE",
          fit.force_through_origin = values$args[["fit.force_through_origin"]] %||% FALSE,
          fit.weights    = values$args[["fit.weights"]] %||% "inverse_var",
          n.MC           = values$args[["n.MC"]] %||% 100,
          verbose        = FALSE,
          txtProgressBar = FALSE
        ),
        error = function(e) NULL
      )
    )
    if (!inherits(fit_result, "RLum.Results")) return(NULL)

    de_data <- Luminescence::get_RLum(fit_result)

    ## Patch the stored RLum.Results object in-place so the plot re-renders.
    sar <- isolate(values$sar_result)
    if (is.null(sar)) return(NULL)

    ## Overwrite the LnLxTnTx.table with the user's edited values.
    lxtx_full <- sar@data$LnLxTnTx.table
    for (col in intersect(colnames(res), colnames(lxtx_full)))
      lxtx_full[[col]] <- res[[col]]
    sar@data$LnLxTnTx.table <- lxtx_full

    ## Replace the dose-response curve fit (drives the DRC panel in the plot).
    ## .plot.data is a list-of-lists when object was passed as a list, so [[1]].
    sar@data$.plot.data[[1]]$GC.fit <- fit_result

    ## Update the De summary columns used by the Checks panel and results tables.
    de_cols <- intersect(c("De", "De.Error", ".De.plot", ".De.raw"),
                         colnames(de_data))
    for (col in de_cols)
      sar@data$data[[col]] <- de_data[[col]][1]

    ## Writing sar_result triggers output$main_plot to re-render.
    values$sar_result <- sar

    ## Also update values$results so the Results / Highlights tabs stay in sync.
    ## input$positions is the list index (not the position number), so use it
    ## directly - values$results is keyed 1..N in the same order as all_positions.
    idx <- as.integer(input$positions)
    current_result <- isolate(values$results[[idx]])
    if (!is.null(current_result) && all(c("De", "De.Error") %in% colnames(de_data))) {
      current_result$De       <- de_data$De[1]
      current_result$De.Error <- de_data$De.Error[1]
      isolate(values$results[[idx]] <- current_result)
    }
  })

  ## Reset button: discard stored edits for the current position, restore the
  ## freshly computed LxTx table and the unmodified RLum.Results object.
  observeEvent(input$lxtx_reset, {
    req(input$positions, values$lxtx_table, values$sar_result_base)
    pos_key <- as.character(as.integer(input$positions))
    values$lxtx_edits[[pos_key]]  <- NULL
    values$lxtx_active_table      <- values$lxtx_table
    values$sar_result              <- values$sar_result_base
  })


  ## Re-run the analysis for one aliquot, apply a given Dose vector to its LxTx
  ## table, refit the DRC and store the result. Returns a list with $skipped =
  ## TRUE (with $table) when the row count does not match, or NULL on failure.
  ## Only called for aliquots other than the currently selected one.
  refit_position <- function(idx, dose) {
    ## aliquot reduced to the selected record types (NULL when none is left)
    filtered <- (values$data_shadow %||% values$data_primary)[idx]
    if (length(filtered) == 0 || is.null(filtered[[1]]) ||
        length(filtered[[1]]@records) == 0)
      return(NULL)

    seed <- get_seed()
    if (!is.null(seed)) set.seed(seed)
    args <- values$args
    args$object      <- filtered
    args$plot        <- FALSE
    args$dose.points <- dose
    res <- RLumShiny:::tryNotify(do.call(analyse_SAR.CWOSL, args))

    ## A dose vector of the wrong length for this aliquot makes the package
    ## error before the row count can be compared. In that case fall back to a
    ## plain run (no dose.points) just to determine the mismatch and report the
    ## aliquot as skipped rather than aborting the whole "apply to all" action.
    if (!inherits(res, "RLum.Results")) {
      args0 <- values$args
      args0$object <- filtered
      args0$plot   <- FALSE
      res0 <- tryCatch(do.call(analyse_SAR.CWOSL, args0), error = function(e) NULL)
      if (inherits(res0, "RLum.Results")) {
        tbl0 <- Luminescence::get_RLum(res0, data.object = "LnLxTnTx.table")
        tbl0 <- tbl0[, setdiff(colnames(tbl0), "UID"), drop = FALSE]
        return(list(skipped = TRUE, table = tbl0))
      }
      return(NULL)
    }

    tbl <- Luminescence::get_RLum(res, data.object = "LnLxTnTx.table")
    tbl <- tbl[, setdiff(colnames(tbl), "UID"), drop = FALSE]
    ## row count mismatch: do not touch this aliquot
    if (nrow(tbl) != length(dose))
      return(list(skipped = TRUE, table = tbl))

    values$lxtx_edits[[as.character(idx)]] <- tbl

    ## refit the dose-response curve with the new dose values
    fit <- tryCatch(
      fit_DoseResponseCurve(
        object         = data.frame(Dose = tbl$Dose,
                                    LxTx = tbl$LxTx,
                                    LxTx.Error = tbl$LxTx.Error),
        mode           = values$args$mode %||% "interpolation",
        fit.method     = values$args[["fit.method"]] %||% "SSE",
        fit.force_through_origin = values$args[["fit.force_through_origin"]] %||% FALSE,
        fit.weights    = values$args[["fit.weights"]] %||% "inverse_var",
        n.MC           = values$args[["n.MC"]] %||% 100,
        verbose        = FALSE,
        txtProgressBar = FALSE
      ),
      error = function(e) NULL
    )
    if (!inherits(fit, "RLum.Results"))
      return(NULL)

    de_data <- Luminescence::get_RLum(fit)
    row <- res@data$data
    de_cols <- intersect(c("De", "De.Error", ".De.plot", ".De.raw"),
                         colnames(de_data))
    for (col in de_cols)
      row[[col]] <- de_data[[col]][1]
    values$results[[idx]] <- row
    list(skipped = FALSE, table = tbl)
  }

  ## "Apply dose to all": copy the Dose column of the currently selected
  ## aliquot to every other aliquot whose LxTx table has the same number of
  ## rows. Aliquots with a different row count are left untouched and reported.
  observeEvent(input$apply_dose_all, {
    req(input$positions, values$lxtx_active_table)
    cur <- as.integer(input$positions)

    ## The doses to copy must reflect any edits the user just typed in the
    ## HOTS widget. lxtx_active_table is intentionally NOT updated on user
    ## edits (and rhandsontable never re-renders mid-edit), so it can hold
    ## stale doses here. Use the persisted edits for the current position
    ## (updated by the HOTS change handler, and what feeds lxtx_active_table
    ## on position switch) so both staleness and the rhandsontable #138 row
    ## inflation are avoided; only fall back to lxtx_active_table.
    stored <- values$lxtx_edits[[as.character(cur)]]
    src_dose <- if (!is.null(stored)) stored$Dose else values$lxtx_active_table$Dose
    n_src <- length(src_dose)
    n <- length(values$all_positions)

    skipped <- character(0)
    withProgress(
      message = "Applying dose to all aliquots",
      detail  = "Refitting dose response curves ...",
      min = 0, max = n,
      expr = {
        for (idx in seq_len(n)) {
          if (idx == cur) next ## the current aliquot already carries these doses
          incProgress(1, detail = paste0("Refitting aliquot #",
                                         values$all_positions[idx]))
          out <- refit_position(idx, src_dose)
          if (is.null(out))
            next
          if (isTRUE(out$skipped))
            skipped <- c(skipped, paste0("#", values$all_positions[idx]))
        }
      }
    )

    if (length(skipped) > 0) {
      showNotification(
        paste0("Dose not applied to aliquot(s) ",
               paste(skipped, collapse = ", "),
               " - number of rows does not match."),
        type = "warning", duration = 8)
    } else {
      showNotification("Dose applied to all other aliquots.",
                       type = "message", duration = 5)
    }
  })


# 11. Results, Highlights & Abanico plot ----------------------------------
   ## build the combined results table shown in the Results / Highlights tabs
  output$results <- DT::renderDT({
    .getResultsTable(values$results)
  }, options = list(pageLength = 10, scrollX = TRUE))

  output$highlights <- DT::renderDT({
    .getResultsTable(values$results, onlyHighlights = TRUE)
  }, options = list(pageLength = 10))

  ## Abanico plot of the De distribution (De and De.Error columns),
  ## rendered as an interactive plotly plot
  output$abanico_plot <- plotly::renderPlotly({
    req(values$results, values$all_positions, input$positions)
    if (length(values$results) == 0)
      return(NULL)

    df <- .getResultsTable(values$results)
    if (is.null(df) || !all(c("De", "De.Error") %in% colnames(df)))
      return(NULL)

    keep <- !is.na(df$De) & !is.na(df$De.Error)
    df <- df[keep, ]
    ## an Abanico plot needs at least two dose values
    if (nrow(df) < 2)
      return(NULL)

    seed <- get_seed()
    if (!is.null(seed)) set.seed(seed)

    ## the computation still touches base graphics (par(no.readonly));
    ## divert to a null device so no plot window is opened
    pd <- grDevices::pdf(NULL)
    on.exit(grDevices::dev.off(), add = TRUE)

    p <- Luminescence::plot_AbanicoPlot(
      data = df[c("De", "De.Error")],
      zlab = "D<sub>e</sub> [s]",
      main = "Equivalent dose distribution",
      interactive = TRUE,
      .shiny = TRUE) |>
      plotly::layout(
        plot_bgcolor  = "rgba(0,0,0,0)",
        paper_bgcolor = "rgba(0,0,0,0)")

    ## the first "Points" trace of the plotly object carries the
    ## precision/std.estimate coordinates of every aliquot, in the same
    ## order as df
    attrs <- p$x$attrs
    pt_trace <- if (length(attrs) > 0) which(
      vapply(attrs, function(a) is.list(a) && identical(a$name, "Points"),
             logical(1), USE.NAMES = FALSE))[1] else NA_integer_
    pts <- if (is.na(pt_trace) || !is.list(attrs[[pt_trace]])) NULL else attrs[[pt_trace]]

    ## mark the point belonging to the currently selected position
    ## (input$positions is the list index, which also indexes the results table)
    if (input$abanico_mark && !is.null(pts)) {
      k <- as.integer(input$positions)
      idx <- match(k, which(keep))
      if (!is.na(idx) && idx <= length(pts$x))
        p <- plotly::add_trace(
          p,
          x = pts$x[idx],
          y = pts$y[idx],
          type = "scatter",
           mode = "markers",
          showlegend = FALSE, hoverinfo = "none",
          marker = list(
            symbol = "circle", color = "red", size = 13,
            line = list(color = "white", width = 1)))
    }

    ## remember the list index of every plotted aliquot so that a click on
    ## the "Points" trace (curve 0, 0-based) can be mapped back to a position
    values$abanico_positions <- which(keep)

    ## give the plot a deterministic source: plotly namespaces its event
    ## inputs as "plotly_click-<source>", so the click lands on
    ## input[["plotly_click-abanico"]] (NOT input$abanico_plot_click)
    p$x$source <- "abanico"
    p <- plotly::event_register(p, "plotly_click")

    p
  })

  ## clicking a data point selects the corresponding aliquot, which in turn
  ## updates all other position-driven views. We read the namespaced event
  ## input (plotly namespaces inputs as "plotly_click-<source>") directly and
  ## parse the JSON payload ourselves: plotly::event_data() would emit an
  ## "event is not registered" warning on the observer's initial flush at
  ## server startup, before the plot has been rendered and registered.
  abanico_click <- reactive({
    raw <- input[["plotly_click-abanico"]]
    if (is.null(raw) || length(raw) == 0)
      return(NULL)
    click <- tryCatch(
      jsonlite::fromJSON(raw, simplifyVector = TRUE),
      error = function(e) NULL)
    if (!is.data.frame(click) || nrow(click) == 0)
      return(NULL)
    click
  })

  observeEvent(abanico_click(), {
    req(values$abanico_positions)
    click <- abanico_click()
    ## only clicks on the "Points" data trace (curve 0) map to an aliquot;
    ## clicks on the red marker or the decorative traces are ignored
    if (click$curveNumber[1] != 0)
      return(NULL)
    j <- click$pointNumber[1] + 1
    if (j < 1 || j > length(values$abanico_positions))
      return(NULL)
    updateNumericInput(session, "positions", value = values$abanico_positions[j])
  })


# 12. Code export ---------------------------------------------------------
  # Build the reproducible R code shown on the "R code" tab and wire up the
  # export handlers (code and plot).
  observe({
    ## printCode() replaces the first argument by `arg1`, so the analysis object
    ## itself never ends up in the generated code and may be NULL here
    # nested renderText({}) for code output on "R plot code" tab
    code.output <- callModule(RLumShiny:::printCode, "printCode",
                              n_inputs = 1,
                              extension = values$file_extension %||% "csv",
                              list(name = "analyse_SAR.CWOSL",
                                   arg1 = "object = data",
                                   args = values$args))

    output$plotCode <- renderText({
      code.output
    })##EndOf::renderText({})

    ## the plot export re-runs the analysis, which needs a data object even
    ## when no curve is selected in the app
    export_args <- values$args
    if (!is.null(export_args) && is.null(export_args$object))
      export_args$object <- values$data_primary

    callModule(RLumShiny:::exportCodeHandler, "export", code = code.output)
    callModule(RLumShiny:::exportPlotHandler, "export", fun = "analyse_SAR.CWOSL",
               args = export_args)
  })


# 13. Session lifecycle ---------------------------------------------------
  session$onSessionEnded(function() {
    stopApp()
  })
}##EndOf::function(input, output)
