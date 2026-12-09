interface usb20_if (
    input logic clk_i,
    input logic rst_ni
);

  // DUT inputs (driven by the driver / testbench)
  logic cio_usb_dp_i;
  logic cio_usb_dn_i;
  logic cio_sense_i;
  // Host-controlled VBUS presence; asserted by default.
  logic drive_vbus = 1'b1;

  // DUT outputs (driven by the USB device)
  logic cio_usb_dp_o;
  logic cio_usb_dn_o;
  logic usb_ref_val_o;
  logic usb_ref_pulse_o; // 1-cycle SOF (Start of Frame) reference pulse from DUT
  logic usb_tx_d_o;
  logic usb_tx_se0_o;
  logic usb_tx_use_d_se0_o;
  logic usb_rx_enable_o;

  // Output enable signals (driven by the USB device)
  logic cio_usb_dp_en_o;
  logic cio_usb_dn_en_o;
  logic cio_usb_oe_o;

  // Always-On observation signals
  logic usb_dp_pullup_en_o;
  logic usb_dn_pullup_en_o;
  logic wake_req_aon_o;

endinterface : usb20_if
