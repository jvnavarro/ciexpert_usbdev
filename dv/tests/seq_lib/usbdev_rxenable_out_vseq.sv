class usbdev_rxenable_out_vseq extends usbdev_base_vseq;
  `uvm_object_utils(usbdev_rxenable_out_vseq)

  localparam int NUM_EPS  = usbdev_reg_pkg::NEndpoints;
  localparam int NUM_ITER = 20;

  function new(string name = "usbdev_rxenable_out_vseq");
    super.new(name);
  endfunction

  virtual task body();
    // change: endpoints to update; enable: 1 = enable, 0 = disable (for those endpoints)
    // preserve: 1 = keep the endpoint; ignored: random values for the preserved endpoints
    bit [NUM_EPS-1:0] change, enable, preserve, ignored, exp_data;
    uvm_reg_data_t    wr_data, rd_data;

    // Known start: preserve = 0 updates every endpoint, so all of them are disabled
    csr_wr(.ptr(ral.rxenable_out), .value(0));
    exp_data = 0;

    for (int i = 0; i < NUM_ITER; i++) begin
      change   = $urandom;
      enable   = change & $urandom;
      exp_data = (exp_data & ~change) | enable;

      // The values written to the preserved endpoints must be ignored by the DUT
      preserve = ~change;
      ignored  = $urandom & preserve;
      wr_data  = (uvm_reg_data_t'(preserve) << 16) | enable | ignored;

      csr_wr(.ptr(ral.rxenable_out), .value(wr_data));
      csr_rd(.ptr(ral.rxenable_out), .value(rd_data));
      `DV_CHECK_EQ(rd_data, exp_data, $sformatf("round %0d: change 0x%03h enable 0x%03h wr 0x%08h",
                                                i, change, enable, wr_data))
    end
  endtask
endclass