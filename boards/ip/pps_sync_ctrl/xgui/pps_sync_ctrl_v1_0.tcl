proc init_gui {IPINST} {
  ipgui::add_param $IPINST -name "Component_Name"
  set page0 [ipgui::add_page $IPINST -name "Configuration"]

  foreach parameter {
    C_S00_AXI_DATA_WIDTH
    C_S00_AXI_ADDR_WIDTH
    GENERATION_WIDTH
    PPS_SEQUENCE_WIDTH
    CDC_SYNC_STAGES
  } {
    ipgui::add_param $IPINST -name $parameter -parent $page0
  }
}

foreach parameter {
  C_S00_AXI_DATA_WIDTH
  C_S00_AXI_ADDR_WIDTH
  GENERATION_WIDTH
  PPS_SEQUENCE_WIDTH
  CDC_SYNC_STAGES
} {
  proc update_PARAM_VALUE.${parameter} [list PARAM_VALUE.${parameter}] {}
  proc validate_PARAM_VALUE.${parameter} [list PARAM_VALUE.${parameter}] {
    return true
  }
  proc update_MODELPARAM_VALUE.${parameter} \
      [list MODELPARAM_VALUE.${parameter} PARAM_VALUE.${parameter}] {
    set parameter_name [lindex [info level 0] 0]
    set parameter_name [string range $parameter_name \
        [string length "update_MODELPARAM_VALUE."] end]
    set model_parameter [set MODELPARAM_VALUE.${parameter_name}]
    set gui_parameter [set PARAM_VALUE.${parameter_name}]
    set_property value [get_property value $gui_parameter] $model_parameter
  }
}
