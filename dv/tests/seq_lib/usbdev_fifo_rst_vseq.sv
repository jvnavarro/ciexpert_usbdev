/*
Test the software-controlled FIFO reset functionality, introduced as
a contingency for error recovery and to permit reconfiguration of the USB device
hardware without resorting to use of the block-level asynchronous reset.

- Populate the USBDEV FIFOs with packets randomly.

- Choose a random set of FIFOs to reset.

- Check the FIFO levels match expectations.

- Note: the handling of the Received Buffer FIFO requires configuration of, and transmission of packets to, the USB device since there is no direct means to inject packets from the CSR side.
*/

class usbdev_fifo_rst_vseq extends usbdev_rx_full_vseq;
  `uvm_object_utils(usbdev_fifo_rst_vseq)

  localparam int AV_OUT_DEPTH   = 8;
  localparam int AV_SETUP_DEPTH = 4;

  function new(string name = "usbdev_fifo_rst_vseq");
    super.new(name);
  endfunction

  virtual task body();
    int       n_out, n_setup, n_rx;  // entries placed in each FIFO
    bit [4:0] avbuf;                 // buffer id; never used by the hardware, any value works

    // The software reset is only safe while the device is disconnected (dut_init connects it)
    csr_wr(.ptr(ral.usbctrl.enable), .value(0));

    n_out   = $urandom_range(1, AV_OUT_DEPTH);
    n_setup = $urandom_range(1, AV_SETUP_DEPTH);

    for (int i = 0; i < n_out; i++) begin
      avbuf = $urandom_range(0, 31);
      csr_wr(.ptr(ral.avoutbuffer), .value(avbuf));
    end
    for (int i = 0; i < n_setup; i++) begin
      avbuf = $urandom_range(0, 31);
      csr_wr(.ptr(ral.avsetupbuffer), .value(avbuf));
    end
    check_levels(n_out, n_setup, 0);

    // Resetting one FIFO must not change the others
    csr_wr(.ptr(ral.fifo_ctrl.avout_rst), .value(1));
    check_levels(0, n_setup, 0);

    csr_wr(.ptr(ral.fifo_ctrl.avsetup_rst), .value(1));
    check_levels(0, 0, 0);

    // The RX FIFO can only be filled by USB packets. Only SETUPs are used because they do not
    // need AV OUT buffers.
    configure_and_connect();  // provides 1 AV SETUP and 1 AV OUT buffer, and connects
    n_rx = $urandom_range(1, 4);
    for (int i = 0; i < n_rx; i++) begin
      avbuf = $urandom_range(0, 31);
      if (i > 0) csr_wr(.ptr(ral.avsetupbuffer), .value(avbuf));  // the 1st buffer is already there
      send_no_pop(1'b1, 0);
    end
    check_levels(1, 0, n_rx);

    // Disconnect before the reset, as required by the register description
    csr_wr(.ptr(ral.usbctrl.enable), .value(0));
    csr_wr(.ptr(ral.fifo_ctrl.rx_rst), .value(1));
    check_levels(1, 0, 0);
  endtask

  // Reads usbstat once and checks the three FIFO levels and the AV full flags
  virtual task check_levels(int exp_out, int exp_setup, int exp_rx);
    uvm_reg_data_t st;
    csr_rd(.ptr(ral.usbstat), .value(st));
    `DV_CHECK_EQ(get_field_val(ral.usbstat.av_out_depth, st),   exp_out,   "av_out_depth")
    `DV_CHECK_EQ(get_field_val(ral.usbstat.av_setup_depth, st), exp_setup, "av_setup_depth")
    `DV_CHECK_EQ(get_field_val(ral.usbstat.rx_depth, st),       exp_rx,    "rx_depth")
    `DV_CHECK_EQ(get_field_val(ral.usbstat.av_out_full, st),    exp_out == AV_OUT_DEPTH,     "av_out_full")
    `DV_CHECK_EQ(get_field_val(ral.usbstat.av_setup_full, st),  exp_setup == AV_SETUP_DEPTH, "av_setup_full")
    // rx_empty is not checked: it reads 0 while the device is disconnected (usbctrl.enable = 0)
  endtask

endclass
