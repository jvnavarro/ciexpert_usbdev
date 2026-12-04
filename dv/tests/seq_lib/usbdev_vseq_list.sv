
// usbdev_base_vseq must be the first one (all the others extend it).
`include "usbdev_base_vseq.sv"
`include "usbdev_smoke_vseq.sv"
`include "usbdev_in_trans_vseq.sv"
`include "usbdev_data_toggle_clear_vseq.sv"
`include "usbdev_av_buffer_vseq.sv"
`include "usbdev_phy_config_pinflip_vseq.sv"
`include "usbdev_phy_pins_sense_vseq.sv"
`include "usbdev_pkt_buffer_vseq.sv"
`include "usbdev_phy_config_tx_osc_test_mode_vseq.sv"
`include "usbdev_aon_wake_resume_vseq.sv"
`include "usbdev_av_overflow_vseq.sv"

`include "usbdev_av_empty_vseq.sv"


`include "usbdev_rx_full_vseq.sv"

